# OS の操作の補助スクリプト(Windows PowerShell 5.1。windowsHost.ts から固定の引数で起動する)。
# 動作ごとに結果の 1 行の JSON を標準出力へ書く。失敗は {"error": "..."} を書いて終了コード 1。
#   runtime : WebView2 の版(EdgeUpdate の pv。HKLM の WOW6432Node、HKCU の順)
#   window  : プロセスの主ウィンドウ(表示中で所有者の無いトップレベル)のタイトル
#   close   : 主ウィンドウへ WM_SYSCOMMAND/SC_CLOSE を送る(× ボタンと同じ OS の経路)
#   keys    : 前面化(AppActivate → 復元と入力の接続による前面化)し、前面になったら SendInput でキーを送る。前面にならなければ何も送らない。
#             記法は SendKeys の一部だけ(修飾は ^、キーは英小文字 1 文字・{F5}・{ESC}、{F5 10} は繰り返し)
#   menu    : 対象プロセスと子孫に属する既定のコンテキストメニューの有無。メニューは主ウィンドウの UIA の子に現れないため、
#             Win32 で列挙したプロセスツリー内の Chrome_WidgetWin_* の可視の最上位ウィンドウ(主ウィンドウ以外)の UIA 部分木の Menu を見る
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('runtime', 'window', 'close', 'keys', 'menu')]
    [string]$Action,
    [int]$ProcessId = 0,
    [string]$Keys = ''
)

$ErrorActionPreference = 'Stop'

function Write-Line([string]$Line) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Line + "`n")
    $stream = [Console]::OpenStandardOutput()
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}

# Win32 の型の読み込みも try の中に置き、失敗を {"error": ...} の 1 行の JSON で返す
try {
    Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;

public static class BfHostWin32
{
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);

    [DllImport("user32.dll")]
    public static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);

    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern IntPtr SetActiveWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern IntPtr SetFocus(IntPtr hWnd);

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    // INPUT の大きさは共用体の最大の要素(MOUSEINPUT)で決まるため、使わなくても定義に含める
    [StructLayout(LayoutKind.Explicit)]
    private struct INPUTUNION
    {
        [FieldOffset(0)]
        public MOUSEINPUT mi;
        [FieldOffset(0)]
        public KEYBDINPUT ki;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT
    {
        public uint type;
        public INPUTUNION u;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("user32.dll")]
    private static extern uint MapVirtualKey(uint uCode, uint uMapType);

    // 1 つのキーの押下または解放を送る。送れなければ false
    public static bool SendKey(ushort virtualKey, bool up)
    {
        INPUT[] inputs = new INPUT[1];
        inputs[0].type = 1; // INPUT_KEYBOARD
        inputs[0].u.ki.wVk = virtualKey;
        inputs[0].u.ki.wScan = (ushort)MapVirtualKey(virtualKey, 0);
        inputs[0].u.ki.dwFlags = up ? 2u : 0u; // KEYEVENTF_KEYUP
        return SendInput(1, inputs, Marshal.SizeOf(typeof(INPUT))) == 1;
    }

    private const uint GW_OWNER = 4;
    private const uint WM_SYSCOMMAND = 0x0112;
    private const long SC_CLOSE = 0xF060;
    private const int SW_RESTORE = 9;

    public static IntPtr FindMainWindow(uint processId)
    {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate (IntPtr h, IntPtr l)
        {
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            if (pid == processId && IsWindowVisible(h) && GetWindow(h, GW_OWNER) == IntPtr.Zero)
            {
                found = h;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    // 可視の最上位ウィンドウの一覧(列挙の順)
    public static System.Collections.Generic.List<IntPtr> VisibleTopLevelWindows()
    {
        System.Collections.Generic.List<IntPtr> list = new System.Collections.Generic.List<IntPtr>();
        EnumWindows(delegate (IntPtr h, IntPtr l)
        {
            if (IsWindowVisible(h))
            {
                list.Add(h);
            }
            return true;
        }, IntPtr.Zero);
        return list;
    }

    public static string ClassNameOf(IntPtr h)
    {
        StringBuilder sb = new StringBuilder(256);
        GetClassName(h, sb, sb.Capacity);
        return sb.ToString();
    }

    public static uint ProcessIdOf(IntPtr h)
    {
        uint pid;
        GetWindowThreadProcessId(h, out pid);
        return pid;
    }

    public static string GetTitle(IntPtr h)
    {
        int length = GetWindowTextLength(h);
        StringBuilder sb = new StringBuilder(length + 1);
        GetWindowText(h, sb, sb.Capacity);
        return sb.ToString();
    }

    public static bool PostClose(IntPtr h)
    {
        return PostMessage(h, WM_SYSCOMMAND, (IntPtr)SC_CLOSE, IntPtr.Zero);
    }

    public static uint ForegroundProcessId()
    {
        uint pid;
        GetWindowThreadProcessId(GetForegroundWindow(), out pid);
        return pid;
    }

    public static uint ThreadIdOf(IntPtr hWnd)
    {
        uint pid;
        return GetWindowThreadProcessId(hWnd, out pid);
    }

    // 前面化ロックの回避。最小化なら復元し、現在の前面のスレッドと対象のスレッドへ入力を一時的に接続して
    // 前面化を要求する。キーは送らない。接続は必ず finally で解除する。
    public static bool ForceForeground(IntPtr target)
    {
        if (IsIconic(target))
        {
            ShowWindow(target, SW_RESTORE);
        }
        uint own = GetCurrentThreadId();
        uint foregroundThread = ThreadIdOf(GetForegroundWindow());
        uint targetThread = ThreadIdOf(target);
        bool attachedForeground = false;
        bool attachedTarget = false;
        try
        {
            if (foregroundThread != 0 && foregroundThread != own)
            {
                attachedForeground = AttachThreadInput(own, foregroundThread, true);
            }
            if (targetThread != 0 && targetThread != own && targetThread != foregroundThread)
            {
                attachedTarget = AttachThreadInput(own, targetThread, true);
            }
            BringWindowToTop(target);
            bool result = SetForegroundWindow(target);
            SetActiveWindow(target);
            SetFocus(target);
            return result;
        }
        finally
        {
            if (attachedTarget)
            {
                AttachThreadInput(own, targetThread, false);
            }
            if (attachedForeground)
            {
                AttachThreadInput(own, foregroundThread, false);
            }
        }
    }
}
'@
} catch {
    Write-Line (ConvertTo-Json -Compress @{ error = "Win32 の型の読み込みに失敗しました: $($_.Exception.Message)" })
    exit 1
}

function Get-MainWindowHandle {
    return [BfHostWin32]::FindMainWindow([uint32]$ProcessId)
}

# 対象プロセスとその子孫(WebView2 の子プロセスを含む)の ID の集合
function Get-ProcessTreeIds([int]$RootId) {
    $children = @{}
    foreach ($process in (Get-CimInstance -ClassName Win32_Process)) {
        $parent = [int]$process.ParentProcessId
        if (-not $children.ContainsKey($parent)) {
            $children[$parent] = New-Object System.Collections.Generic.List[int]
        }
        $children[$parent].Add([int]$process.ProcessId)
    }
    $ids = New-Object System.Collections.Generic.HashSet[int]
    $queue = New-Object System.Collections.Generic.Queue[int]
    [void]$ids.Add($RootId)
    $queue.Enqueue($RootId)
    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        if ($children.ContainsKey($current)) {
            foreach ($child in $children[$current]) {
                if ($ids.Add($child)) {
                    $queue.Enqueue($child)
                }
            }
        }
    }
    return ,$ids
}

function Invoke-Runtime {
    $registryPaths = @(
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}",
        "HKCU:\SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"
    )
    $version = $null
    foreach ($registryPath in $registryPaths) {
        if (Test-Path -LiteralPath $registryPath) {
            $pv = (Get-ItemProperty -LiteralPath $registryPath -Name pv -ErrorAction SilentlyContinue).pv
            if (-not [string]::IsNullOrEmpty($pv)) {
                $version = [string]$pv
                break
            }
        }
    }
    Write-Line (ConvertTo-Json -Compress @{ action = 'runtime'; webView2Version = $version })
}

function Invoke-Window {
    $handle = Get-MainWindowHandle
    if ($handle.ToInt64() -eq 0) {
        Write-Line (ConvertTo-Json -Compress @{ action = 'window'; found = $false; title = $null })
        return
    }
    $title = [BfHostWin32]::GetTitle($handle)
    Write-Line (ConvertTo-Json -Compress @{ action = 'window'; found = $true; title = $title })
}

function Invoke-Close {
    $handle = Get-MainWindowHandle
    if ($handle.ToInt64() -eq 0) {
        Write-Line (ConvertTo-Json -Compress @{ action = 'close'; delivered = $false; reason = '主ウィンドウが見つかりません' })
        return
    }
    if (-not [BfHostWin32]::PostClose($handle)) {
        Write-Line (ConvertTo-Json -Compress @{ action = 'close'; delivered = $false; reason = '閉じる要求を送れませんでした' })
        return
    }
    Write-Line (ConvertTo-Json -Compress @{ action = 'close'; delivered = $true; reason = $null })
}

function Write-KeysResult([bool]$Delivered, [object]$Reason) {
    Write-Line (ConvertTo-Json -Compress @{ action = 'keys'; delivered = $Delivered; reason = $Reason })
}

# 対象のプロセスが前面になるまで、指定のミリ秒まで短く待つ(前面になったら真)
function Wait-Foreground([int]$Milliseconds) {
    $target = [uint32]$ProcessId
    $deadline = [DateTime]::UtcNow.AddMilliseconds($Milliseconds)
    while (([BfHostWin32]::ForegroundProcessId() -ne $target) -and ([DateTime]::UtcNow -lt $deadline)) {
        Start-Sleep -Milliseconds 50
    }
    return ([BfHostWin32]::ForegroundProcessId() -eq $target)
}

# 診断用の前面のプロセス名(取得できなければ $null)
function Get-ForegroundProcessName {
    $foregroundId = [BfHostWin32]::ForegroundProcessId()
    if ($foregroundId -eq 0) {
        return $null
    }
    $process = Get-Process -Id ([int]$foregroundId) -ErrorAction SilentlyContinue
    if ($null -eq $process) {
        return $null
    }
    return $process.ProcessName
}

# キーの記法を、修飾の有無・仮想キーコード・回数に分ける
function ConvertFrom-KeyNotation([string]$Notation) {
    if ($Notation -cnotmatch '^(?<ctrl>\^)?(?:(?<letter>[a-z])|\{(?<name>F5|ESC)(?: (?<count>[1-9][0-9]?))?\})$') {
        throw "対応していないキーの記法です: $Notation"
    }
    if ($Matches.ContainsKey('letter')) {
        $virtualKey = [int][char]$Matches['letter'].ToUpperInvariant()
    } else {
        $virtualKey = @{ F5 = 0x74; ESC = 0x1B }[$Matches['name']]
    }
    $count = 1
    if ($Matches.ContainsKey('count')) {
        $count = [int]$Matches['count']
    }
    return @{ Ctrl = $Matches.ContainsKey('ctrl'); VirtualKey = [uint16]$virtualKey; Count = $count }
}

function Send-Key([uint16]$VirtualKey, [bool]$Up) {
    if (-not [BfHostWin32]::SendKey($VirtualKey, $Up)) {
        throw 'SendInput でキーを送れませんでした'
    }
}

# Ctrl は対象のキーと分けて送り、前後に間隔を置いて押し続ける。SendKeys の一括の送信では、CI で
# 文字キーに Ctrl の修飾が付かずに届くことがあった(#26)
function Send-Keystroke([hashtable]$Stroke) {
    $control = [uint16]0x11
    try {
        if ($Stroke.Ctrl) {
            Send-Key $control $false
            Start-Sleep -Milliseconds 50
        }
        for ($i = 0; $i -lt $Stroke.Count; $i += 1) {
            Send-Key $Stroke.VirtualKey $false
            Start-Sleep -Milliseconds 10
            Send-Key $Stroke.VirtualKey $true
            Start-Sleep -Milliseconds 10
        }
    } finally {
        # 途中で失敗しても Ctrl を押したままにしない
        if ($Stroke.Ctrl) {
            Start-Sleep -Milliseconds 50
            [void][BfHostWin32]::SendKey($control, $true)
        }
    }
}

function Invoke-Keys {
    $stroke = ConvertFrom-KeyNotation $Keys
    $handle = Get-MainWindowHandle
    if ($handle.ToInt64() -eq 0) {
        Write-KeysResult $false '主ウィンドウが見つかりません'
        return
    }
    $target = [uint32]$ProcessId
    $shell = New-Object -ComObject WScript.Shell
    # (1) 従来どおり AppActivate。戻り値は判定に使わず、前面の確認で判定する(最小化からの復帰には時間がかかる)
    [void]$shell.AppActivate($ProcessId)
    $activated = Wait-Foreground 2000
    # (2) 前面にならなければ、復元と入力の接続で前面化を要求する(キーは送らない)
    if (-not $activated) {
        [void][BfHostWin32]::ForceForeground($handle)
        $activated = Wait-Foreground 2000
    }
    if (-not $activated) {
        $reason = '前面化できません'
        $foregroundName = Get-ForegroundProcessName
        if ($null -ne $foregroundName) {
            $reason = "$reason(前面は $foregroundName のままでした)"
        }
        Write-KeysResult $false $reason
        return
    }
    # 送信の直前にも前面を確かめる(待ちの後に別のウィンドウへ移っていないか)
    if ([BfHostWin32]::ForegroundProcessId() -ne $target) {
        Write-KeysResult $false '送信の直前に前面が変わりました'
        return
    }
    Send-Keystroke $stroke
    # SendInput は処理の完了を待たないため、少し置いてから前面を確かめる
    Start-Sleep -Milliseconds 100
    # 送信の後にも確かめる。前面が変わっていれば、キーは別のウィンドウへ届いた可能性がある
    if ([BfHostWin32]::ForegroundProcessId() -ne $target) {
        Write-KeysResult $false '送信の後に前面が変わりました(キーが別のウィンドウへ届いた可能性があります)'
        return
    }
    Write-KeysResult $true $null
}

# 既定のコンテキストメニューの検出。WebView2 のメニューは UI Automation のルート直下に現れないため、
# 開いている間に現れる Chrome_WidgetWin_* の可視の最上位ウィンドウ(主ウィンドウ以外・プロセスツリー内)の部分木を見る
function Invoke-Menu {
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $mainHandle = Get-MainWindowHandle
    $treeIds = Get-ProcessTreeIds $ProcessId
    $menuCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Menu
    )
    $itemCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::MenuItem
    )
    $found = $null
    foreach ($popup in [BfHostWin32]::VisibleTopLevelWindows()) {
        if ($popup.ToInt64() -eq $mainHandle.ToInt64()) {
            continue
        }
        if (-not $treeIds.Contains([int][BfHostWin32]::ProcessIdOf($popup))) {
            continue
        }
        $className = [BfHostWin32]::ClassNameOf($popup)
        if (-not $className.StartsWith('Chrome_WidgetWin_', [System.StringComparison]::Ordinal)) {
            continue
        }
        $menu = $null
        try {
            $element = [System.Windows.Automation.AutomationElement]::FromHandle($popup)
            $menu = $element.FindFirst([System.Windows.Automation.TreeScope]::Subtree, $menuCondition)
        } catch {
            # 列挙の後に閉じたウィンドウは、部分木を読めないので候補から外す
            continue
        }
        if ($null -ne $menu) {
            $items = @($menu.FindAll([System.Windows.Automation.TreeScope]::Children, $itemCondition) | ForEach-Object { [string]$_.Current.Name })
            $found = @{ windowClass = $className; items = $items }
            break
        }
    }
    Write-Line (ConvertTo-Json -Compress -Depth 4 @{ action = 'menu'; menuOpen = ($null -ne $found); menu = $found })
}

try {
    if ($Action -ne 'runtime' -and $ProcessId -le 0) {
        throw "対象のプロセス ID が不正です: $ProcessId"
    }
    switch ($Action) {
        'runtime' { Invoke-Runtime }
        'window' { Invoke-Window }
        'close' { Invoke-Close }
        'keys' { Invoke-Keys }
        'menu' { Invoke-Menu }
    }
} catch {
    Write-Line (ConvertTo-Json -Compress @{ error = $_.Exception.Message })
    exit 1
}
