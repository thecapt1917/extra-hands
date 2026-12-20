const std = @import("std");
const builtin = @import("builtin");

/// Windows Job Object helper: attaches spawned children so grandchildren are
/// terminated with the parent (JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE).
pub const Handle = if (builtin.os.tag == .windows) std.os.windows.HANDLE else void;
pub const Job = ?Handle;

pub fn attach(handles: []const std.os.windows.HANDLE) Job {
    if (comptime builtin.os.tag != .windows) return null;
    return attachWindows(handles);
}

pub fn terminate(job: Job) void {
    if (comptime builtin.os.tag != .windows) return;
    if (job) |h| _ = Kernel32.TerminateJobObject(h, 1);
}

pub fn close(job: Job) void {
    if (comptime builtin.os.tag != .windows) return;
    if (job) |h| std.os.windows.CloseHandle(h);
}

const Kernel32 = struct {
    const windows = std.os.windows;
    const DWORD = windows.DWORD;
    extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*anyopaque, lpName: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(hJob: windows.HANDLE, infoClass: DWORD, lpInfo: *anyopaque, cbInfo: DWORD) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(hJob: windows.HANDLE, hProcess: windows.HANDLE) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn TerminateJobObject(hJob: windows.HANDLE, uExitCode: DWORD) callconv(.winapi) windows.BOOL;
};

const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: extern struct {
        PerProcessUserTimeLimit: std.os.windows.LARGE_INTEGER,
        PerJobUserTimeLimit: std.os.windows.LARGE_INTEGER,
        LimitFlags: std.os.windows.DWORD,
        MinimumWorkingSetSize: usize,
        MaximumWorkingSetSize: usize,
        ActiveProcessLimit: std.os.windows.DWORD,
        Affinity: std.os.windows.ULONG_PTR,
        PriorityClass: std.os.windows.DWORD,
        SchedulingClass: std.os.windows.DWORD,
    },
    IoInfo: extern struct {
        ReadOperationCount: u64,
        WriteOperationCount: u64,
        OtherOperationCount: u64,
        ReadTransferCount: u64,
        WriteTransferCount: u64,
        OtherTransferCount: u64,
    },
    ProcessMemoryLimit: usize,
    JobMemoryLimit: usize,
    PeakProcessMemoryUsed: usize,
    PeakJobMemoryUsed: usize,
};

fn attachWindows(handles: []const std.os.windows.HANDLE) Job {
    if (comptime builtin.os.tag != .windows) return null;
    const windows = std.os.windows;
    const DWORD = windows.DWORD;
    const JOB_OBJECT_EXTENDED_LIMIT_INFO_CLASS: DWORD = 9;
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x2000;

    const job = Kernel32.CreateJobObjectW(null, null) orelse return null;
    var info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std.mem.zeroes(JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
    info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (Kernel32.SetInformationJobObject(job, JOB_OBJECT_EXTENDED_LIMIT_INFO_CLASS, @ptrCast(&info), @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) == .FALSE) {
        windows.CloseHandle(job);
        return null;
    }
    for (handles) |h| {
        if (Kernel32.AssignProcessToJobObject(job, h) == .FALSE) {
            windows.CloseHandle(job);
            return null;
        }
    }
    return job;
}

test "winjob no-op compiles on every host" {
    const h = attach(&.{});
    terminate(h);
    close(h);
}
