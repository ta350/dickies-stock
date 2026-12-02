# PDFgear 設定DB (pdfdata.db) を読み書きするための共通関数
# PDFgear 同梱の e_sqlite3.dll を直接呼び出します (追加インストール不要)。
# 使い方: . "$PSScriptRoot\PDFgearSqlite.ps1"

function Initialize-PgSqlite {
    param([string]$AppDir = "$env:ProgramFiles\PDFgear")
    $dll = Join-Path $AppDir 'e_sqlite3.dll'
    if (-not (Test-Path $dll)) {
        $dll2 = Join-Path "${env:ProgramFiles(x86)}\PDFgear" 'e_sqlite3.dll'
        if (Test-Path $dll2) { $dll = $dll2 } else { throw "e_sqlite3.dll が見つかりません ($dll)" }
    }
    if (-not ('PgSqlite' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class PgSqlite {
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr LoadLibraryW(string p);
    [DllImport("e_sqlite3", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("e_sqlite3", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_close(IntPtr db);
    [DllImport("e_sqlite3", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_busy_timeout(IntPtr db, int ms);
    [DllImport("e_sqlite3", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int n, out IntPtr stmt, IntPtr tail);
    [DllImport("e_sqlite3", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_step(IntPtr stmt);
    [DllImport("e_sqlite3", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_finalize(IntPtr stmt);
    [DllImport("e_sqlite3", CallingConvention = CallingConvention.Cdecl)] static extern IntPtr sqlite3_column_text(IntPtr stmt, int i);
    [DllImport("e_sqlite3", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_column_bytes(IntPtr stmt, int i);
    [DllImport("e_sqlite3", CallingConvention = CallingConvention.Cdecl)] static extern int sqlite3_bind_text(IntPtr stmt, int i, byte[] val, int n, IntPtr destructor);
    [DllImport("e_sqlite3", CallingConvention = CallingConvention.Cdecl)] static extern IntPtr sqlite3_errmsg(IntPtr db);

    static bool loaded = false;
    public static void Load(string path) {
        if (loaded) return;
        if (LoadLibraryW(path) == IntPtr.Zero) throw new Exception("e_sqlite3.dll の読み込みに失敗しました (エラー " + Marshal.GetLastWin32Error() + ")");
        loaded = true;
    }
    static byte[] U(string s) { return Encoding.UTF8.GetBytes(s + "\0"); }
    static string Col(IntPtr st, int i) {
        IntPtr p = sqlite3_column_text(st, i);
        if (p == IntPtr.Zero) return null;
        int n = sqlite3_column_bytes(st, i);
        byte[] b = new byte[n];
        Marshal.Copy(p, b, 0, n);
        return Encoding.UTF8.GetString(b);
    }
    static string Err(IntPtr db) {
        IntPtr p = sqlite3_errmsg(db);
        return p == IntPtr.Zero ? "" : Marshal.PtrToStringAnsi(p);
    }
    static IntPtr Open(string path, bool write) {
        IntPtr db;
        int rc = sqlite3_open_v2(U(path), out db, write ? 2 : 1, IntPtr.Zero);
        if (rc != 0) { string e = Err(db); sqlite3_close(db); throw new Exception("DBを開けません: " + e); }
        sqlite3_busy_timeout(db, 5000);
        return db;
    }
    public static Dictionary<string, string> ReadConfigs(string path) {
        var d = new Dictionary<string, string>();
        IntPtr db = Open(path, false);
        try {
            IntPtr st;
            if (sqlite3_prepare_v2(db, U("SELECT key, value FROM configs"), -1, out st, IntPtr.Zero) != 0) throw new Exception(Err(db));
            try {
                int rc;
                while ((rc = sqlite3_step(st)) == 100) { d[Col(st, 0)] = Col(st, 1); }
                if (rc != 101) throw new Exception("読み取りエラー: " + Err(db));
            } finally { sqlite3_finalize(st); }
        } finally { sqlite3_close(db); }
        return d;
    }
    public static void SetConfig(string path, string key, string value) {
        IntPtr db = Open(path, true);
        try {
            IntPtr st;
            string sql = "INSERT INTO configs(key, value) VALUES(?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value";
            if (sqlite3_prepare_v2(db, U(sql), -1, out st, IntPtr.Zero) != 0) throw new Exception(Err(db));
            try {
                sqlite3_bind_text(st, 1, U(key), -1, new IntPtr(-1));
                sqlite3_bind_text(st, 2, U(value), -1, new IntPtr(-1));
                if (sqlite3_step(st) != 101) throw new Exception("書き込みエラー: " + Err(db));
            } finally { sqlite3_finalize(st); }
        } finally { sqlite3_close(db); }
    }
}
'@
    }
    [PgSqlite]::Load($dll)
}

function Get-PgDbPath {
    return Join-Path $env:LOCALAPPDATA 'PDFgear\AppData\pdfdata.db'
}
