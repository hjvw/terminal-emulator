const std = @import("std");
const rl = @import("raylib");
const posix = std.posix;
const c = @cImport({
    @cInclude("stdlib.h");
    @cInclude("fcntl.h");
    @cInclude("termios.h");
    @cInclude("sys/ioctl.h");
});

const TIOCSWINSZ = if (@import("builtin").os.tag == .macos) 1074295912 else 0x5414;

const COLOR_WHITE = rl.Color{ .r = 220, .g = 220, .b = 220, .a = 255 };
const COLOR_RED = rl.Color{ .r = 255, .g = 85, .b = 85, .a = 255 };
const COLOR_GREEN = rl.Color{ .r = 80, .g = 250, .b = 123, .a = 255 };
const COLOR_YELLOW = rl.Color{ .r = 241, .g = 250, .b = 140, .a = 255 };
const COLOR_BLUE = rl.Color{ .r = 80, .g = 140, .b = 255, .a = 255 };
const COLOR_CYAN = rl.Color{ .r = 139, .g = 233, .b = 253, .a = 255 };
const COLOR_MAGENTA = rl.Color{ .r = 255, .g = 121, .b = 198, .a = 255 };
const COLOR_SELECT = rl.Color{ .r = 80, .g = 140, .b = 255, .a = 90 };

const KEY_REPEAT_DELAY = 0.4;
const KEY_REPEAT_RATE = 0.05;

const Cell = struct {
    char: u8,
    color: rl.Color,
};
const Config = struct {
    font_size: i32 = 20,
    font_path: []const u8 = "",
    window_width: i32 = 1000,
    window_height: i32 = 700,
    bg_color: [4]u8 = .{ 10, 10, 12, 255 },
    text_color: [4]u8 = .{ 220, 220, 220, 255 },
    cursor_color: [4]u8 = .{ 80, 140, 255, 255 },

    fn getBgColor(self: Config) rl.Color {
        return rl.Color{ .r = self.bg_color[0], .g = self.bg_color[1], .b = self.bg_color[2], .a = self.bg_color[3] };
    }
    fn getTextColor(self: Config) rl.Color {
        return rl.Color{ .r = self.text_color[0], .g = self.text_color[1], .b = self.text_color[2], .a = self.text_color[3] };
    }
    fn getCursorColor(self: Config) rl.Color {
        return rl.Color{ .r = self.cursor_color[0], .g = self.cursor_color[1], .b = self.cursor_color[2], .a = self.cursor_color[3] };
    }
};

var global_config = Config{};

fn loadConfig(allocator: std.mem.Allocator) Config {
    const file = std.fs.cwd().openFile("config.json", .{}) catch return Config{};
    defer file.close();

    const size = file.getEndPos() catch return Config{};
    const buffer = allocator.alloc(u8, size) catch return Config{};
    defer allocator.free(buffer);

    _ = file.readAll(buffer) catch return Config{};

    const parsed = std.json.parseFromSlice(Config, allocator, buffer, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed }) catch return Config{};
    defer parsed.deinit();

    var final_config = parsed.value;

    if (final_config.font_path.len > 0) {
        final_config.font_path = allocator.dupe(u8, final_config.font_path) catch "";
    }

    return final_config;
}

const TerminalInstance = struct {
    grid: [][]Cell,
    cursor_x: usize = 0,
    cursor_y: usize = 0,
    allocator: std.mem.Allocator,
    fd_master: posix.fd_t,
    rows: usize,
    cols: usize,
    ansi_state: enum { Normal, Esc, Bracket } = .Normal,
    current_color: rl.Color = COLOR_WHITE,
    param_buf: [32]u8 = undefined,
    param_idx: usize = 0,
    sel_start: ?usize = null,
    sel_end: ?usize = null,
    is_typing: bool = false,

    fn init(alloc: std.mem.Allocator) !*TerminalInstance {
        const self = try alloc.create(TerminalInstance);
        const master_fd = try posix.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);

        // Grant and unlock
        _ = c.grantpt(master_fd);
        _ = c.unlockpt(master_fd);

        const slave_name_ptr = c.ptsname(master_fd);
        if (slave_name_ptr == null) {
            return error.PtsNameFailed;
        }
        const slave_name = std.mem.span(slave_name_ptr);

        const pid = try posix.fork();
        if (pid == 0) {
            _ = posix.setsid() catch {};
            const slave_fd = try posix.open(slave_name, .{ .ACCMODE = .RDWR }, 0);
            try posix.dup2(slave_fd, 0);
            try posix.dup2(slave_fd, 1);
            try posix.dup2(slave_fd, 2);

            posix.close(master_fd);
            posix.close(slave_fd);

            const env = [_:null]?[*:0]u8{ @as([*:0]u8, @constCast("TERM=xterm-256color")), @as([*:0]u8, @constCast("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")), @as([*:0]u8, @constCast("PS1=\x1b[32m\x1b[0m\x1b[34m\\w\x1b[0m\\$ ")), @as([*:0]u8, @constCast("PROMPT_COMMAND=")), null };

            const args = [_:null]?[*:0]u8{ @as([*:0]u8, @constCast("/bin/bash")), @as([*:0]u8, @constCast("--norc")), @as([*:0]u8, @constCast("-i")), null };

            const exec_err = posix.execveZ("/bin/bash", &args, &env);
            std.debug.print("execve failed: {}\n", .{exec_err});
            posix.exit(1);
        }

        self.* = .{
            .grid = &[_][]Cell{},
            .allocator = alloc,
            .fd_master = master_fd,
            .rows = 0,
            .cols = 0,
        };

        return self;
    }

    fn resize(self: *TerminalInstance, new_width: i32, new_height: i32) !void {
        const char_w = @divFloor(global_config.font_size, 2) + 1;
        const char_h = global_config.font_size + 2;
        const new_cols = @max(@as(usize, @intCast(@divFloor(new_width - 40, char_w))), 1);
        const new_rows = @max(@as(usize, @intCast(@divFloor(new_height - 80, char_h))), 1);
        if (new_cols == self.cols and new_rows == self.rows) return;

        const new_grid = try self.allocator.alloc([]Cell, new_rows);
        for (new_grid) |*row| {
            row.* = try self.allocator.alloc(Cell, new_cols);
            for (row.*) |*cell| cell.* = .{ .char = ' ', .color = COLOR_WHITE };
        }

        const min_rows = @min(self.rows, new_rows);
        const min_cols = @min(self.cols, new_cols);
        for (0..min_rows) |y| @memcpy(new_grid[y][0..min_cols], self.grid[y][0..min_cols]);

        for (self.grid) |row| {
            self.allocator.free(row);
        }
        if (self.grid.len > 0) {
            self.allocator.free(self.grid);
        }

        self.grid = new_grid;
        self.rows = new_rows;
        self.cols = new_cols;

        const ws = extern struct { r: u16, c: u16, x: u16, y: u16 }{ .r = @intCast(self.rows), .c = @intCast(self.cols), .x = 0, .y = 0 };
        _ = c.ioctl(self.fd_master, TIOCSWINSZ, @intFromPtr(&ws));
    }

    fn processChar(self: *TerminalInstance, char: u8) void {
        switch (self.ansi_state) {
            .Normal => {
                if (char == 27) {
                    self.ansi_state = .Esc;
                } else if (char == '\n') {
                    self.cursor_y += 1;
                    if (self.cursor_y >= self.rows) self.scroll();
                    self.is_typing = false;
                } else if (char == '\r') {
                    self.cursor_x = 0;
                } else if (char == 8 or char == 127) {
                    if (self.cursor_x > 0) self.cursor_x -= 1;
                } else if (char == 9) {
                    self.cursor_x = (self.cursor_x + 8) & ~@as(usize, 7);
                    if (self.cursor_x >= self.cols) self.cursor_x = self.cols - 1;
                } else if (char >= 32) {
                    if (self.cursor_x >= self.cols) {
                        self.cursor_x = 0;
                        self.cursor_y += 1;
                        if (self.cursor_y >= self.rows) self.scroll();
                    }

                    const final_color =
                        if (self.is_typing and self.current_color.r == COLOR_WHITE.r)
                            COLOR_YELLOW
                        else
                            self.current_color;

                    self.grid[self.cursor_y][self.cursor_x] = .{ .char = char, .color = final_color };
                    self.cursor_x += 1;
                }
            },
            .Esc => {
                if (char == '[') {
                    self.ansi_state = .Bracket;
                    self.param_idx = 0;
                    @memset(&self.param_buf, 0);
                } else self.ansi_state = .Normal;
            },
            .Bracket => {
                if ((char >= '0' and char <= '9') or char == ';' or char == '?') {
                    if (self.param_idx < self.param_buf.len - 1) {
                        self.param_buf[self.param_idx] = char;
                        self.param_idx += 1;
                    }
                } else {
                    switch (char) {
                        'm' => {
                            var iter = std.mem.splitScalar(u8, self.param_buf[0..self.param_idx], ';');
                            while (iter.next()) |p_str| {
                                if (p_str.len == 0 or std.mem.eql(u8, p_str, "?")) continue;
                                const code = std.fmt.parseInt(u8, p_str, 10) catch 0;
                                switch (code) {
                                    0 => self.current_color = COLOR_WHITE,
                                    31 => self.current_color = COLOR_RED,
                                    32 => self.current_color = COLOR_GREEN,
                                    33 => self.current_color = COLOR_YELLOW,
                                    34 => self.current_color = COLOR_BLUE,
                                    35 => self.current_color = COLOR_MAGENTA,
                                    36 => self.current_color = COLOR_CYAN,
                                    37 => self.current_color = COLOR_WHITE,
                                    else => {},
                                }
                            }
                        },
                        'H', 'f' => {
                            self.cursor_x = 0;
                            self.cursor_y = 0;
                        },
                        'A' => {
                            if (self.cursor_y > 0) self.cursor_y -= 1;
                        },
                        'B' => {
                            if (self.cursor_y < self.rows - 1) self.cursor_y += 1;
                        },
                        'C' => {
                            if (self.cursor_x < self.cols - 1) self.cursor_x += 1;
                        },
                        'D' => {
                            if (self.cursor_x > 0) self.cursor_x -= 1;
                        },
                        'K' => {
                            var x = self.cursor_x;
                            while (x < self.cols) : (x += 1) {
                                self.grid[self.cursor_y][x] = .{ .char = ' ', .color = self.current_color };
                            }
                        },
                        'J' => {
                            for (self.grid) |row| {
                                for (row) |*cell|
                                    cell.* = .{ .char = ' ', .color = self.current_color };
                            }
                            self.cursor_x = 0;
                            self.cursor_y = 0;
                        },
                        else => {},
                    }
                    self.ansi_state = .Normal;
                }
            },
        }
    }

    fn scroll(self: *TerminalInstance) void {
        for (0..self.rows - 1) |i|
            @memcpy(self.grid[i], self.grid[i + 1]);

        for (self.grid[self.rows - 1]) |*cell|
            cell.* = .{ .char = ' ', .color = global_config.getTextColor() };

        self.cursor_y = self.rows - 1;
    }
};

const KeyHandler = struct {
    key: rl.KeyboardKey,
    timer: f32 = 0,
    repeat_timer: f32 = 0,

    fn update(self: *KeyHandler, fd: posix.fd_t, msg: []const u8) void {
        if (rl.isKeyDown(self.key)) {
            if (rl.isKeyPressed(self.key)) {
                _ = posix.write(fd, msg) catch 0;
                self.timer = 0;
            } else {
                self.timer += rl.getFrameTime();
                if (self.timer >= KEY_REPEAT_DELAY) {
                    self.repeat_timer += rl.getFrameTime();
                    if (self.repeat_timer >= KEY_REPEAT_RATE) {
                        _ = posix.write(fd, msg) catch 0;
                        self.repeat_timer = 0;
                    }
                }
            }
        } else {
            self.timer = 0;
            self.repeat_timer = 0;
        }
    }
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    global_config = loadConfig(allocator);
    defer if (global_config.font_path.len > 0) {
        allocator.free(global_config.font_path);
    };
    rl.setConfigFlags(.{ .window_resizable = true, .vsync_hint = true, .window_undecorated = true });

    rl.initWindow(global_config.window_width, global_config.window_height, "terminal");
    defer rl.closeWindow();

    // Default font init should be without try if it's not a zig error in the bindings
    var terminal_font = try rl.getFontDefault();

    if (global_config.font_path.len > 0) {
        const path_z = try allocator.dupeZ(u8, global_config.font_path);
        defer allocator.free(path_z);

        // Load font using default parameters for Raylib (often safer on Metal)
        if (rl.loadFontEx(path_z, global_config.font_size, null)) |f| {
            terminal_font = f;
            rl.setTextureFilter(terminal_font.texture, rl.TextureFilter.bilinear);
        } else |_| {
            std.debug.print("ERROR: FONT not loaded from {s}.\n", .{path_z});
        }
    }
    rl.setTargetFPS(60);

    var drag_offset = rl.Vector2{ .x = 0, .y = 0 };
    var is_dragging = false;
    var is_resizing = false;

    var tabs = std.ArrayListUnmanaged(*TerminalInstance){};
    defer {
        for (tabs.items) |t| {
            for (t.grid) |row| allocator.free(row);
            allocator.free(t.grid);
            allocator.destroy(t);
        }
        tabs.deinit(allocator);
    }

    try tabs.append(allocator, try TerminalInstance.init(allocator));
    var active_tab: usize = 0;
    try tabs.items[0].resize(rl.getScreenWidth(), rl.getScreenHeight());

    var h_up = KeyHandler{ .key = .up };
    var h_down = KeyHandler{ .key = .down };
    var h_left = KeyHandler{ .key = .left };
    var h_right = KeyHandler{ .key = .right };
    var h_back = KeyHandler{ .key = .backspace };

    while (!rl.windowShouldClose()) {
        if (tabs.items.len == 0) continue;
        const term = tabs.items[active_tab];
        const m_pos = rl.getMousePosition();
        const sw = @as(f32, @floatFromInt(rl.getScreenWidth()));
        const sh = @as(f32, @floatFromInt(rl.getScreenHeight()));

        if (rl.isMouseButtonPressed(.left)) {
            if (m_pos.x > sw - 25 and m_pos.y > sh - 25) {
                is_resizing = true;
            } else if (m_pos.y < 42 and m_pos.x > 80) {
                is_dragging = true;
                drag_offset = m_pos;
            }
        }

        if (is_resizing) {
            if (rl.isMouseButtonDown(.left)) {
                const delta = rl.getMouseDelta();
                if (delta.x != 0 or delta.y != 0) {
                    const new_w = @as(i32, @intCast(rl.getScreenWidth())) + @as(i32, @intFromFloat(delta.x));
                    const new_h = @as(i32, @intCast(rl.getScreenHeight())) + @as(i32, @intFromFloat(delta.y));

                    if (new_w > 400 and new_h > 300) {
                        rl.setWindowSize(new_w, new_h);
                        for (tabs.items) |t| try t.resize(new_w, new_h);
                    }
                }
            } else {
                is_resizing = false;
            }
        }

        if (is_dragging) {
            if (rl.isMouseButtonDown(.left)) {
                const w_pos = rl.getWindowPosition();
                const nx = w_pos.x + (m_pos.x - drag_offset.x);
                const ny = w_pos.y + (m_pos.y - drag_offset.y);
                rl.setWindowPosition(@intFromFloat(nx), @intFromFloat(ny));
            } else {
                is_dragging = false;
            }
        }

        if (rl.isWindowResized()) {
            for (tabs.items) |t|
                try t.resize(rl.getScreenWidth(), rl.getScreenHeight());
        }

        const is_ctrl = rl.isKeyDown(.left_control) or rl.isKeyDown(.right_control);
        const is_shift = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift);

        if (is_ctrl and rl.isKeyPressed(.t)) {
            const new_t = try TerminalInstance.init(allocator);
            try new_t.resize(rl.getScreenWidth(), rl.getScreenHeight());
            try tabs.append(allocator, new_t);
            active_tab = tabs.items.len - 1;
        }

        if (is_ctrl and rl.isKeyPressed(.tab)) {
            active_tab = (active_tab + 1) % tabs.items.len;
        }
        if (is_ctrl and rl.isKeyPressed(.w) and tabs.items.len > 1) {
            const t = tabs.items[active_tab];
            for (t.grid) |row| t.allocator.free(row);
            t.allocator.destroy(t);
            for (active_tab..tabs.items.len - 1) |i| tabs.items[i] = tabs.items[i + 1];
            tabs.items.len -= 1;
            if (active_tab >= tabs.items.len) active_tab = tabs.items.len - 1;
        }

        const current_idx = term.cursor_y * term.cols + term.cursor_x;
        if (is_shift) {
            if (term.sel_start == null) term.sel_start = current_idx;
            term.sel_end = current_idx;
        } else if (rl.isKeyPressed(.up) or rl.isKeyPressed(.down) or rl.isKeyPressed(.left) or rl.isKeyPressed(.right)) {
            term.sel_start = null;
            term.sel_end = null;
        }

        if (is_ctrl) {
            h_up.update(term.fd_master, "\x1b[1;5A");
            h_down.update(term.fd_master, "\x1b[1;5B");
            h_right.update(term.fd_master, "\x1b[1;5C");
            h_left.update(term.fd_master, "\x1b[1;5D");
        } else {
            h_up.update(term.fd_master, "\x1b[A");
            h_down.update(term.fd_master, "\x1b[B");
            h_right.update(term.fd_master, "\x1b[C");
            h_left.update(term.fd_master, "\x1b[D");
        }

        if (rl.isKeyDown(.backspace)) h_back.update(term.fd_master, if (is_ctrl) "\x17" else "\x7f");
        if (rl.isKeyPressed(.tab) and !is_ctrl) _ = posix.write(term.fd_master, "\t") catch 0;

        if (is_ctrl and is_shift and rl.isKeyPressed(.c)) {
            if (term.sel_start != null and term.sel_end != null) {
                const s = @min(term.sel_start.?, term.sel_end.?);
                const e = @max(term.sel_start.?, term.sel_end.?);
                const len = e - s + 1;
                var buf = try allocator.alloc(u8, len + 1);
                defer allocator.free(buf);
                for (0..len) |i| {
                    const idx = s + i;
                    buf[i] = term.grid[idx / term.cols][idx % term.cols].char;
                }
                buf[len] = 0;
                rl.setClipboardText(@ptrCast(buf[0..len :0]));
            }
        } else if (is_ctrl and is_shift and rl.isKeyPressed(.v)) {
            const clipboard = rl.getClipboardText();
            if (clipboard.len > 0) {
                term.is_typing = true;
                _ = posix.write(term.fd_master, clipboard) catch 0;
            }
        }

        if (is_ctrl and !is_shift and rl.isKeyPressed(.c)) {
            term.is_typing = false;
            _ = posix.write(term.fd_master, "\x03") catch 0;
        }

        if (rl.isKeyPressed(.enter)) {
            _ = posix.write(term.fd_master, "\r") catch 0;
        } else if (!is_ctrl) {
            var ch = rl.getCharPressed();
            if (ch > 0) term.is_typing = true;
            while (ch > 0) {
                const b = [_]u8{@intCast(ch)};
                _ = posix.write(term.fd_master, &b) catch 0;
                ch = rl.getCharPressed();
            }
        }

        for (tabs.items) |t| {
            var read_buf: [4096]u8 = undefined;
            var pfd = [1]posix.pollfd{.{ .fd = t.fd_master, .events = posix.POLL.IN, .revents = 0 }};
            if (posix.poll(&pfd, 0) catch 0 > 0) {
                const n = posix.read(t.fd_master, &read_buf) catch 0;
                for (read_buf[0..n]) |char| t.processChar(char);
            }
        }

        rl.beginDrawing();
        rl.clearBackground(global_config.getBgColor());
        rl.drawRectangleGradientV(0, 0, rl.getScreenWidth(), 120, rl.Color{ .r = 20, .g = 20, .b = 24, .a = 120 }, rl.Color{ .r = 10, .g = 10, .b = 12, .a = 0 });

        rl.drawRectangle(0, 0, rl.getScreenWidth(), 42, rl.Color{ .r = 24, .g = 24, .b = 28, .a = 255 });
        rl.drawRectangle(0, 42, rl.getScreenWidth(), 1, rl.Color{ .r = 60, .g = 60, .b = 70, .a = 120 });

        const close_rect = rl.Rectangle{ .x = 15, .y = 13, .width = 16, .height = 16 };
        if (rl.checkCollisionPointRec(m_pos, close_rect)) {
            rl.drawCircle(23, 21, 7, rl.Color.red);
            if (rl.isMouseButtonPressed(.left)) break;
        } else rl.drawCircle(23, 21, 7, rl.Color{ .r = 200, .g = 60, .b = 60, .a = 255 });

        const max_rect = rl.Rectangle{ .x = 38, .y = 13, .width = 16, .height = 16 };
        if (rl.checkCollisionPointRec(m_pos, max_rect)) {
            rl.drawCircle(46, 21, 7, COLOR_GREEN);
            if (rl.isMouseButtonPressed(.left)) {
                if (rl.isWindowMaximized()) rl.restoreWindow() else rl.maximizeWindow();
            }
        } else rl.drawCircle(46, 21, 7, rl.Color{ .r = 60, .g = 180, .b = 60, .a = 255 });

        rl.drawRectangleRounded(rl.Rectangle{ .x = 10, .y = 45, .width = sw - 20, .height = sh - 55 }, 0.03, 8, rl.Color{ .r = 18, .g = 18, .b = 22, .a = 255 });
        rl.drawRectangleRoundedLines(rl.Rectangle{ .x = 10, .y = 45, .width = sw - 20, .height = sh - 55 }, 0.03, 8, rl.Color{ .r = 60, .g = 60, .b = 70, .a = 120 });

        rl.drawLineEx(.{ .x = sw - 15, .y = sh - 5 }, .{ .x = sw - 5, .y = sh - 15 }, 2, rl.Color.gray);
        rl.drawLineEx(.{ .x = sw - 10, .y = sh - 5 }, .{ .x = sw - 5, .y = sh - 10 }, 2, rl.Color.gray);

        const tab_spacing: i32 = 110;
        for (0..tabs.items.len) |i| {
            const bx: i32 = @as(i32, @intCast(i)) * tab_spacing + 80;
            const active = (i == active_tab);
            if (active) rl.drawRectangleRounded(rl.Rectangle{ .x = @floatFromInt(bx), .y = 8, .width = 100, .height = 26 }, 0.4, 6, rl.Color{ .r = 40, .g = 40, .b = 48, .a = 255 });
            var b_text: [32:0]u8 = undefined;
            const label = try std.fmt.bufPrintZ(&b_text, "term {d}", .{i + 1});
            rl.drawText(label, bx + 12, 13, 16, if (active) COLOR_WHITE else rl.Color.gray);
        }

        const cw: i32 = @divFloor(global_config.font_size, 2) + 1;
        const ch: i32 = global_config.font_size + 2;

        for (term.grid, 0..) |row, y| {
            for (row, 0..) |cell, x| {
                const tx = @as(i32, @intCast(x)) * cw + 20;
                const ty = @as(i32, @intCast(y)) * ch + 55;

                if (term.sel_start != null and term.sel_end != null) {
                    const idx = y * term.cols + x;
                    const s = @min(term.sel_start.?, term.sel_end.?);
                    const e = @max(term.sel_start.?, term.sel_end.?);
                    if (idx >= s and idx <= e) rl.drawRectangle(tx, ty, cw, ch, COLOR_SELECT);
                }

                if (cell.char >= 32) {
                    var b = [2:0]u8{ cell.char, 0 };
                    rl.drawTextEx(terminal_font, &b, .{ .x = @floatFromInt(tx), .y = @floatFromInt(ty) }, @floatFromInt(global_config.font_size), 1, cell.color);
                }
            }
        }

        rl.drawRectangle(@intCast(term.cursor_x * @as(usize, @intCast(cw)) + 20), @intCast(term.cursor_y * @as(usize, @intCast(ch)) + 55), 2, global_config.font_size, global_config.getCursorColor());
        rl.endDrawing();
    }
}
