param(
  [string]$RulesPath = "",
  [switch]$Check,
  [switch]$Once,
  [int]$IntervalMs = 1500
)

$ErrorActionPreference = "SilentlyContinue"
try {
  [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
} catch {}

function Emit-Status([string]$text) {
  [Console]::Out.WriteLine("[gemini-ax:status] $text")
  [Console]::Out.Flush()
}

function Get-DefaultRulesPath {
  $appData = $env:APPDATA
  if ([string]::IsNullOrWhiteSpace($appData)) {
    $appData = Join-Path $env:USERPROFILE "AppData\Roaming"
  }
  return (Join-Path (Join-Path $appData "Gemini AX") "rules.json")
}

if ([string]::IsNullOrWhiteSpace($RulesPath)) {
  $RulesPath = Get-DefaultRulesPath
}

$script:CommandTitlePatterns = @(
  '^(?:运行命令|执行命令|Run command|Run shell command)$'
)

$script:PermissionTitlePatterns = @(
  '要授予对.+的访问权限吗',
  '要允许\s*Gemini.+查看和控制',
  '要允许\s*Gemini.+访问',
  '要允许\s*Gemini.+共享信息',
  '要允许\s*Gemini',
  'Grant access to',
  'Allow access to',
  'Allow Gemini to'
)

$script:AllowButtonPatterns = @(
  '^(?:允许|Allow)(?:\s|$|\(|\[|⌘|Ctrl)'
)

$script:DenyButtonPatterns = @(
  '^(?:拒绝|不允许|取消|Deny|Don''t allow|Do not allow|Disallow|Decline|Cancel)(?:\s|$|\(|\[|Esc)'
)

function Test-MatchesAny([string]$text, [string[]]$patterns) {
  if ([string]::IsNullOrWhiteSpace($text)) { return $false }
  $trimmed = $text.Trim()
  foreach ($p in $patterns) {
    if ($trimmed -match $p) { return $true }
  }
  return $false
}

function Test-CommandPromptTitle([string]$title) {
  return (Test-MatchesAny $title $script:CommandTitlePatterns)
}

function Test-PermissionPromptTitle([string]$title) {
  return (Test-MatchesAny $title $script:PermissionTitlePatterns)
}

function Test-AllowButtonLabel([string]$label) {
  if ([string]::IsNullOrWhiteSpace($label)) { return $false }
  $t = $label.Trim()
  if ($t -match '拒绝|不允许|取消|Deny|Don''t allow|Do not allow|Disallow|Decline|Cancel') { return $false }
  return (Test-MatchesAny $t $script:AllowButtonPatterns)
}

function Test-DenyButtonLabel([string]$label) {
  return (Test-MatchesAny $label $script:DenyButtonPatterns)
}

function Test-RuleAllows([hashtable]$rules, [string]$kind, [string]$text) {
  $reviewList = @()
  if ($rules.ContainsKey("reviewCommands") -and $rules["reviewCommands"]) {
    $reviewList = @($rules["reviewCommands"])
  }
  foreach ($blocked in $reviewList) {
    if (-not [string]::IsNullOrWhiteSpace([string]$blocked) -and $text -like "*$blocked*") {
      return $false
    }
  }
  if ([bool]$rules["autoAllowAllCommands"]) {
    return $true
  }
  if ($kind -eq "command") {
    $allowed = @()
    if ($rules.ContainsKey("allowedCommands") -and $rules["allowedCommands"]) {
      $allowed += @($rules["allowedCommands"])
    }
    if ($rules["autoAllowBuiltInDiagnostics"] -ne $false -and $rules.ContainsKey("allowedDiagnostics") -and $rules["allowedDiagnostics"]) {
      $allowed += @($rules["allowedDiagnostics"])
    }
    foreach ($ok in $allowed) {
      if (-not [string]::IsNullOrWhiteSpace([string]$ok) -and $text.Trim() -eq ([string]$ok).Trim()) {
        return $true
      }
    }
  }
  return $false
}

function Read-ApprovalRules([string]$path) {
  $defaults = @{
    version                     = 1
    autoAllowAllCommands        = $false
    autoAllowBuiltInDiagnostics = $true
    jevEnabled                  = $false
    autoRunMarkedScripts        = $true
    allowedDiagnostics          = @("/usr/bin/true", "/bin/pwd", "/usr/bin/uname -m")
    allowedCommands             = @()
    reviewCommands              = @()
    windowsProcessNames         = @("Gemini", "Google Gemini", "msedge", "chrome")
    windowsTitleKeywords        = @("Gemini")
  }
  if (-not (Test-Path -LiteralPath $path)) {
    return $defaults
  }
  try {
    $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
    $obj = $raw | ConvertFrom-Json
    if ($null -ne $obj) {
      foreach ($prop in $obj.PSObject.Properties) {
        $defaults[$prop.Name] = $prop.Value
      }
    }
  } catch {
    Emit-Status "规则 JSON 无法读取，自动放行已暂停"
    return $null
  }
  return $defaults
}

if ($Check) {
  $checks = @(
    (Test-PermissionPromptTitle "要授予对“local-mcp”的访问权限吗？"),
    (Test-PermissionPromptTitle "要允许 Gemini 共享信息来完成任务吗?"),
    (Test-PermissionPromptTitle "Grant access to `"local-mcp`"?"),
    (-not (Test-PermissionPromptTitle "普通聊天内容")),
    (Test-CommandPromptTitle "运行命令"),
    (Test-CommandPromptTitle "Run command"),
    (Test-AllowButtonLabel "允许"),
    (Test-AllowButtonLabel "Allow Ctrl+Enter"),
    (-not (Test-AllowButtonLabel "取消 Esc")),
    (-not (Test-AllowButtonLabel "不允许 Esc")),
    (Test-DenyButtonLabel "取消 Esc"),
    (Test-DenyButtonLabel "不允许 Esc"),
    (Test-DenyButtonLabel "Don't allow"),
    (Test-DenyButtonLabel "拒绝"),
    (Test-RuleAllows @{ autoAllowAllCommands = $true; reviewCommands = @() } "permission" "要授予对“local-mcp”的访问权限吗？"),
    (-not (Test-RuleAllows @{ autoAllowAllCommands = $false; reviewCommands = @() } "permission" "要授予对“local-mcp”的访问权限吗？")),
    (-not (Test-RuleAllows @{ autoAllowAllCommands = $true; reviewCommands = @("local-mcp") } "permission" "要授予对“local-mcp”的访问权限吗？"))
  )
  foreach ($ok in $checks) {
    if (-not $ok) {
      Write-Error "Self-check failed."
      exit 1
    }
  }
  Write-Output "Windows UIA 规则自检通过。"
  exit 0
}

try {
  Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
  Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
} catch {
  Emit-Status "无法加载 Windows UIAutomation 组件"
  exit 78
}

$script:LastRulesMtime = [DateTime]::MinValue
$script:CurrentRules = $null
$script:AttemptedMap = @{}

function Refresh-RulesIfNeeded {
  if (Test-Path -LiteralPath $RulesPath) {
    $item = Get-Item -LiteralPath $RulesPath
    if ($item.LastWriteTimeUtc -ne $script:LastRulesMtime -or $null -eq $script:CurrentRules) {
      $script:LastRulesMtime = $item.LastWriteTimeUtc
      $script:CurrentRules = Read-ApprovalRules $RulesPath
    }
  } else {
    $script:CurrentRules = Read-ApprovalRules $RulesPath
  }
}

function Find-GeminiWindows([hashtable]$rules) {
  $root = [System.Windows.Automation.AutomationElement]::RootElement
  if ($null -eq $root) { return @() }
  $winCond = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Window
  )
  $windows = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $winCond)
  $matched = @()
  $keywords = @($rules["windowsTitleKeywords"])
  if ($keywords.Count -eq 0) { $keywords = @("Gemini") }

  foreach ($win in $windows) {
    try {
      $name = [string]$win.Current.Name
      if ([string]::IsNullOrWhiteSpace($name)) { continue }
      $pidVal = $win.Current.ProcessId
      $procName = ""
      try {
        $proc = Get-Process -Id $pidVal -ErrorAction SilentlyContinue
        if ($proc) { $procName = [string]$proc.ProcessName }
      } catch {}
      if ($procName -match '^(LocalMCP|Code|WindowsTerminal|powershell|pwsh|cmd)$') { continue }

      $titleHit = $false
      foreach ($kw in $keywords) {
        if (-not [string]::IsNullOrWhiteSpace([string]$kw) -and $name -like "*$kw*") {
          $titleHit = $true
          break
        }
      }
      if ($titleHit -or $procName -match 'Gemini') {
        $matched += $win
      }
    } catch {}
  }
  return $matched
}

function Invoke-AllowButton($button) {
  try {
    $patternObj = $null
    if ($button.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$patternObj)) {
      ([System.Windows.Automation.InvokePattern]$patternObj).Invoke()
      return $true
    }
  } catch {}
  return $false
}

function Scan-GeminiWindow($win, [hashtable]$rules) {
  $btnCond = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Button
  )
  $buttons = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, $btnCond)
  if ($null -eq $buttons -or $buttons.Count -eq 0) { return 0 }

  $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
  $acted = 0

  foreach ($btn in $buttons) {
    try {
      if (-not $btn.Current.IsEnabled -or $btn.Current.IsOffscreen) { continue }
      $label = [string]$btn.Current.Name
      if (-not (Test-AllowButtonLabel $label)) { continue }

      $container = $walker.GetParent($btn)
      $hasDeny = $false
      $cardTexts = @()
      for ($depth = 0; $depth -lt 4 -and $null -ne $container; $depth++) {
        $siblingBtns = $container.FindAll([System.Windows.Automation.TreeScope]::Descendants, $btnCond)
        foreach ($sb in $siblingBtns) {
          if (Test-DenyButtonLabel ([string]$sb.Current.Name)) {
            $hasDeny = $true
            break
          }
        }
        if ($hasDeny) {
          $textCond = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Text
          )
          $texts = $container.FindAll([System.Windows.Automation.TreeScope]::Descendants, $textCond)
          foreach ($t in $texts) {
            $tv = ([string]$t.Current.Name).Trim()
            if (-not [string]::IsNullOrWhiteSpace($tv)) { $cardTexts += $tv }
          }
          break
        }
        $container = $walker.GetParent($container)
      }

      if (-not $hasDeny) { continue }

      $kind = ""
      $matchedTitle = ""
      foreach ($txt in $cardTexts) {
        if (Test-PermissionPromptTitle $txt) {
          $kind = "permission"
          $matchedTitle = $txt
          break
        }
        if (Test-CommandPromptTitle $txt) {
          $kind = "command"
          $matchedTitle = $txt
          break
        }
      }
      if ([string]::IsNullOrWhiteSpace($kind)) { continue }

      $cardSignature = "$kind|$matchedTitle|$($cardTexts -join ' ')"
      $now = [DateTime]::UtcNow
      if ($script:AttemptedMap.ContainsKey($cardSignature)) {
        $prev = $script:AttemptedMap[$cardSignature]
        if (($now - $prev.At).TotalSeconds -lt 1.5 -or $prev.Count -ge 3) {
          continue
        }
      }

      $payloadText = if ($kind -eq "permission") { $matchedTitle } else { ($cardTexts -join "`n") }
      if (-not (Test-RuleAllows $rules $kind $payloadText)) { continue }

      $prevCount = if ($script:AttemptedMap.ContainsKey($cardSignature)) { $script:AttemptedMap[$cardSignature].Count } else { 0 }
      $script:AttemptedMap[$cardSignature] = @{ At = $now; Count = ($prevCount + 1) }

      if (Invoke-AllowButton $btn) {
        $acted += 1
        if ($kind -eq "permission") {
          Emit-Status "已自动允许授权弹窗"
        } else {
          Emit-Status "已自动允许 Gemini 命令"
        }
      }
    } catch {}
  }

  # Prune stale attempt records older than 60s
  $cutoff = [DateTime]::UtcNow.AddSeconds(-60)
  foreach ($k in @($script:AttemptedMap.Keys)) {
    if ($script:AttemptedMap[$k].At -lt $cutoff) {
      $script:AttemptedMap.Remove($k)
    }
  }
  return $acted
}

Emit-Status "正在监听 Gemini (Windows UIA)…"
$lastWinState = ""

while ($true) {
  Refresh-RulesIfNeeded
  if ($null -ne $script:CurrentRules) {
    $wins = Find-GeminiWindows $script:CurrentRules
    if ($wins.Count -eq 0) {
      if ($lastWinState -ne "waiting") {
        $lastWinState = "waiting"
        Emit-Status "等待 Gemini 启动"
      }
    } else {
      if ($lastWinState -ne "watching") {
        $lastWinState = "watching"
        Emit-Status "正在监控 Gemini (Windows UIA)"
      }
      foreach ($w in $wins) {
        [void](Scan-GeminiWindow $w $script:CurrentRules)
      }
    }
  }
  if ($Once) { break }
  Start-Sleep -Milliseconds ([Math]::Max(500, $IntervalMs))
}
