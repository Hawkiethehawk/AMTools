# Universal AMDA scheduled worker adapter (agy, codex, omp, extensible registry).
# Dot-source this file from run_amda_after_amdc.ps1 or tests.

$script:AmdaDefaultAutoWorkerOrder = @('agy', 'omp', 'codex')
$script:AmdaWorkerRegistry = [ordered]@{}

function Register-AmdaWorkerProvider {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Name,
    [Parameter(Mandatory = $true)]
    [scriptblock]$FindExecutable,
    [Parameter(Mandatory = $true)]
    [scriptblock]$BuildInvocation,
    [Parameter(Mandatory = $true)]
    [scriptblock]$ExtractFinalMessage,
    [string]$ResultExtension = 'result.json'
  )

  $key = $Name.Trim().ToLowerInvariant()
  if ([string]::IsNullOrWhiteSpace($key)) {
    throw 'Worker provider name must not be empty'
  }
  $script:AmdaWorkerRegistry[$key] = [pscustomobject]@{
    Name = $key
    FindExecutable = $FindExecutable
    BuildInvocation = $BuildInvocation
    ExtractFinalMessage = $ExtractFinalMessage
    ResultExtension = $ResultExtension
  }
}

function ConvertTo-SafeTrimmedString($Value) {
  if ($null -eq $Value) { return '' }
  return ([string]$Value).Trim()
}

function Read-Utf8FileText([string]$PathValue) {
  if ([string]::IsNullOrWhiteSpace($PathValue) -or -not (Test-Path -LiteralPath $PathValue -PathType Leaf)) {
    return ''
  }
  return [System.IO.File]::ReadAllText($PathValue, [System.Text.UTF8Encoding]::new($false))
}

function Find-FirstExistingFile([string[]]$Candidates) {
  foreach ($candidate in @($Candidates)) {
    if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
      return (Resolve-Path -LiteralPath $candidate).Path
    }
  }
  return $null
}

function Get-AmdaApplicationCommandPath([string]$CommandName) {
  $cmd = Get-Command $CommandName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
    return $cmd.Source
  }
  return $null
}

function New-AmdaWorkerBootstrapPrompt([string]$PromptFile) {
  return "Read the UTF-8 instruction file at `"$PromptFile`" in full and execute every requirement and hard boundary inside it without omission."
}

function Extract-OmpAssistantText([object]$Message) {
  if ($null -eq $Message) { return '' }
  $parts = [System.Collections.Generic.List[string]]::new()
  $content = $Message.content
  if ($content -is [string]) {
    if (-not [string]::IsNullOrWhiteSpace($content)) { [void]$parts.Add($content) }
  } else {
    foreach ($block in @($content)) {
      if ($null -eq $block) { continue }
      if ($block -is [string]) {
        if (-not [string]::IsNullOrWhiteSpace($block)) { [void]$parts.Add($block) }
      } elseif ([string]$block.type -eq 'text' -and $null -ne $block.text) {
        [void]$parts.Add([string]$block.text)
      }
    }
  }
  return (($parts -join '').Trim())
}

Register-AmdaWorkerProvider `
  -Name 'agy' `
  -ResultExtension 'agy-result.json' `
  -FindExecutable {
    $candidates = @(
      $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe' } else { '' }),
      $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'agy\bin\agy.cmd' } else { '' }),
      (Get-AmdaApplicationCommandPath 'agy.exe'),
      (Get-AmdaApplicationCommandPath 'agy.cmd')
    )
    return (Find-FirstExistingFile $candidates)
  } `
  -BuildInvocation {
    param($Context)
    $bootstrap = New-AmdaWorkerBootstrapPrompt $Context.PromptFile
    $args = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @('--dangerously-skip-permissions', '--disable-slash-commands', '--output-format', 'json', '--add-dir', $Context.AmdcProjectDir)) {
      [void]$args.Add([string]$a)
    }
    if (-not [string]::IsNullOrWhiteSpace($Context.Model)) {
      [void]$args.Add('--model')
      [void]$args.Add($Context.Model.Trim())
    }
    [void]$args.Add('--print')
    [void]$args.Add($bootstrap)
    return [pscustomobject]@{
      Arguments = @($args)
      WorkingDirectory = $Context.AmdaProjectDir
      StdinMode = 'close'
    }
  } `
  -ExtractFinalMessage {
    param($Context, $ProcessResult)
    $raw = ([string]$ProcessResult.StdOut).Trim()
    if (-not [string]::IsNullOrWhiteSpace($raw) -and -not [string]::IsNullOrWhiteSpace($Context.ResultFile)) {
      [System.IO.File]::WriteAllText($Context.ResultFile, $raw, [System.Text.UTF8Encoding]::new($false))
    }
    if ($ProcessResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) {
      return ''
    }
    $parsed = $null
    try {
      $parsed = $raw | ConvertFrom-Json
    } catch {
      return ''
    }
    if ($null -eq $parsed -or [string]$parsed.status -ne 'SUCCESS') {
      return ''
    }
    return ([string]$parsed.response).Trim()
  }

Register-AmdaWorkerProvider `
  -Name 'codex' `
  -ResultExtension 'codex-result.log' `
  -FindExecutable {
    $candidates = @(
      $(if ($env:APPDATA) { Join-Path $env:APPDATA 'npm\codex.cmd' } else { '' }),
      (Get-AmdaApplicationCommandPath 'codex.exe'),
      (Get-AmdaApplicationCommandPath 'codex.cmd')
    )
    return (Find-FirstExistingFile $candidates)
  } `
  -BuildInvocation {
    param($Context)
    $args = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @('exec', '--dangerously-bypass-approvals-and-sandbox', '--cd', $Context.AmdaProjectDir, '--color', 'never', '--output-last-message', $Context.LastMessageFile)) {
      [void]$args.Add([string]$a)
    }
    if (-not [string]::IsNullOrWhiteSpace($Context.Model)) {
      [void]$args.Add('--model')
      [void]$args.Add($Context.Model.Trim())
    }
    [void]$args.Add('-')
    return [pscustomobject]@{
      Arguments = @($args)
      WorkingDirectory = $Context.AmdaProjectDir
      StdinMode = 'prompt'
    }
  } `
  -ExtractFinalMessage {
    param($Context, $ProcessResult)
    $raw = [string]$ProcessResult.StdOut
    if (-not [string]::IsNullOrWhiteSpace($raw) -and -not [string]::IsNullOrWhiteSpace($Context.ResultFile)) {
      [System.IO.File]::WriteAllText($Context.ResultFile, $raw, [System.Text.UTF8Encoding]::new($false))
    }
    if ($ProcessResult.ExitCode -ne 0) {
      return ''
    }
    return (ConvertTo-SafeTrimmedString (Read-Utf8FileText $Context.LastMessageFile))
  }

Register-AmdaWorkerProvider `
  -Name 'omp' `
  -ResultExtension 'omp-result.jsonl' `
  -FindExecutable {
    $candidates = @(
      $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'omp\omp.exe' } else { '' }),
      $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'omp\omp.cmd' } else { '' }),
      (Get-AmdaApplicationCommandPath 'omp.exe'),
      (Get-AmdaApplicationCommandPath 'omp.cmd')
    )
    return (Find-FirstExistingFile $candidates)
  } `
  -BuildInvocation {
    param($Context)
    $bootstrap = New-AmdaWorkerBootstrapPrompt $Context.PromptFile
    $args = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @('--print', '--mode', 'json', '--no-session', '--no-lsp', '--auto-approve', '--cwd', $Context.AmdaProjectDir, '--add-dir', $Context.AmdcProjectDir)) {
      [void]$args.Add([string]$a)
    }
    if (-not [string]::IsNullOrWhiteSpace($Context.Model)) {
      [void]$args.Add('--model')
      [void]$args.Add($Context.Model.Trim())
    }
    [void]$args.Add($bootstrap)
    return [pscustomobject]@{
      Arguments = @($args)
      WorkingDirectory = $Context.AmdaProjectDir
      # Critical: omp --print blocks waiting on open non-TTY stdin unless closed immediately.
      StdinMode = 'close'
    }
  } `
  -ExtractFinalMessage {
    param($Context, $ProcessResult)
    $raw = ([string]$ProcessResult.StdOut).Trim()
    if (-not [string]::IsNullOrWhiteSpace($raw) -and -not [string]::IsNullOrWhiteSpace($Context.ResultFile)) {
      [System.IO.File]::WriteAllText($Context.ResultFile, $raw, [System.Text.UTF8Encoding]::new($false))
    }
    if ($ProcessResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) {
      return ''
    }
    $lastAgentEnd = $null
    $lastTurnEnd = $null
    foreach ($line in ($raw -split '\r?\n')) {
      $trimmed = $line.Trim()
      if ([string]::IsNullOrWhiteSpace($trimmed) -or -not $trimmed.StartsWith('{')) { continue }
      try {
        $evt = $trimmed | ConvertFrom-Json
      } catch {
        continue
      }
      if ([string]$evt.type -eq 'agent_end') {
        $lastAgentEnd = $evt
      } elseif ([string]$evt.type -eq 'turn_end') {
        $lastTurnEnd = $evt
      }
    }
    $assistantMessage = $null
    if ($null -ne $lastAgentEnd -and $null -ne $lastAgentEnd.messages) {
      $assistants = @($lastAgentEnd.messages | Where-Object { [string]$_.role -eq 'assistant' })
      if ($assistants.Count -gt 0) {
        $assistantMessage = $assistants[-1]
      }
    }
    if ($null -eq $assistantMessage -and $null -ne $lastTurnEnd -and $null -ne $lastTurnEnd.message -and [string]$lastTurnEnd.message.role -eq 'assistant') {
      $assistantMessage = $lastTurnEnd.message
    }
    if ($null -eq $assistantMessage) {
      return ''
    }
    $stopReason = ([string]$assistantMessage.stopReason).Trim().ToLowerInvariant()
    if ($stopReason -in @('error', 'aborted', 'failed', 'cancelled', 'canceled', 'timeout')) {
      return ''
    }
    return (Extract-OmpAssistantText $assistantMessage)
  }

function Read-AmdaWorkerSettingsFromConfig([string]$ConfigFile) {
  if ([string]::IsNullOrWhiteSpace($ConfigFile) -or -not (Test-Path -LiteralPath $ConfigFile -PathType Leaf)) {
    return $null
  }
  try {
    $cfg = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -ne $cfg -and $null -ne $cfg.PSObject.Properties['amda']) {
      return $cfg.amda
    }
  } catch {}
  return $null
}

function Resolve-AmdaWorkerConfig {
  param(
    [string]$Worker = '',
    [string]$WorkerModel = '',
    [string]$ConfigFile = '',
    [string[]]$AutoOrder = $script:AmdaDefaultAutoWorkerOrder
  )

  $amdaCfg = Read-AmdaWorkerSettingsFromConfig $ConfigFile

  # Precedence: explicit parameter > env var > amdc-config.json (amda.worker) > auto
  $requestedWorker = ''
  $workerSource = 'auto'
  if (-not [string]::IsNullOrWhiteSpace($Worker)) {
    $requestedWorker = $Worker.Trim().ToLowerInvariant()
    $workerSource = 'parameter'
  } elseif (-not [string]::IsNullOrWhiteSpace($env:AMDA_WORKER)) {
    $requestedWorker = $env:AMDA_WORKER.Trim().ToLowerInvariant()
    $workerSource = 'env'
  } elseif ($null -ne $amdaCfg -and $null -ne $amdaCfg.PSObject.Properties['worker'] -and -not [string]::IsNullOrWhiteSpace([string]$amdaCfg.worker)) {
    $requestedWorker = ([string]$amdaCfg.worker).Trim().ToLowerInvariant()
    $workerSource = 'config'
  } else {
    $requestedWorker = 'auto'
    $workerSource = 'auto'
  }

  $selectedProvider = $null
  $selectedExecutable = $null
  if ($requestedWorker -eq 'auto') {
    $probeOrder = @($AutoOrder | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    foreach ($candidateName in $probeOrder) {
      if (-not $script:AmdaWorkerRegistry.Contains($candidateName)) { continue }
      $provider = $script:AmdaWorkerRegistry[$candidateName]
      $exe = & $provider.FindExecutable
      if (-not [string]::IsNullOrWhiteSpace($exe)) {
        $selectedProvider = $provider
        $selectedExecutable = $exe
        break
      }
    }
    if ($null -eq $selectedProvider) {
      throw ("No supported AMDA worker CLI is available (checked: {0}). Install agy, omp, or codex." -f ($probeOrder -join ', '))
    }
  } else {
    if (-not $script:AmdaWorkerRegistry.Contains($requestedWorker)) {
      $supported = @($script:AmdaWorkerRegistry.Keys) -join ', '
      throw "Unsupported AMDA worker '$requestedWorker' (from $workerSource). Supported workers: auto, $supported"
    }
    $provider = $script:AmdaWorkerRegistry[$requestedWorker]
    $exe = & $provider.FindExecutable
    if ([string]::IsNullOrWhiteSpace($exe)) {
      throw "Requested AMDA worker '$requestedWorker' (from $workerSource) executable is not available; refusing silent fallback."
    }
    $selectedProvider = $provider
    $selectedExecutable = $exe
  }

  # Model precedence: parameter > env var > config amda.models.<worker> > config amda.workerModel > ''
  $resolvedModel = ''
  if (-not [string]::IsNullOrWhiteSpace($WorkerModel)) {
    $resolvedModel = $WorkerModel.Trim()
  } elseif (-not [string]::IsNullOrWhiteSpace($env:AMDA_WORKER_MODEL)) {
    $resolvedModel = $env:AMDA_WORKER_MODEL.Trim()
  } elseif ($null -ne $amdaCfg) {
    if ($null -ne $amdaCfg.PSObject.Properties['models'] -and $null -ne $amdaCfg.models) {
      $perWorkerProp = @($amdaCfg.models.PSObject.Properties | Where-Object { $_.Name -ieq $selectedProvider.Name }) | Select-Object -First 1
      if ($null -ne $perWorkerProp -and -not [string]::IsNullOrWhiteSpace([string]$perWorkerProp.Value)) {
        $resolvedModel = ([string]$perWorkerProp.Value).Trim()
      }
    }
    if ([string]::IsNullOrWhiteSpace($resolvedModel) -and $null -ne $amdaCfg.PSObject.Properties['workerModel'] -and -not [string]::IsNullOrWhiteSpace([string]$amdaCfg.workerModel)) {
      $resolvedModel = ([string]$amdaCfg.workerModel).Trim()
    }
  }

  return [pscustomobject]@{
    Worker = $selectedProvider.Name
    Model = $resolvedModel
    Executable = $selectedExecutable
    Source = $workerSource
    ResultExtension = $selectedProvider.ResultExtension
    Provider = $selectedProvider
  }
}

function Resolve-AmdaDirectNodeShim([string]$File) {
  if ([System.IO.Path]::GetExtension($File) -notin @('.cmd', '.bat') -or -not [System.IO.File]::Exists($File)) {
    return $null
  }
  $text = [System.IO.File]::ReadAllText($File, [System.Text.UTF8Encoding]::new($false))
  $dir = [System.IO.Path]::GetDirectoryName($File)
  if ($text -match '"%_prog%"\s+"%dp0%\\([^"]+\.(?:js|cjs|mjs))"\s+%\*') {
    $scriptPath = Join-Path $dir $Matches[1]
    if ([System.IO.File]::Exists($scriptPath)) {
      $localNode = Join-Path $dir 'node.exe'
      $nodeExe = if ([System.IO.File]::Exists($localNode)) { $localNode } else { Get-AmdaApplicationCommandPath 'node.exe' }
      if ($nodeExe) { return @{ Node = $nodeExe; Script = $scriptPath } }
    }
  }
  if ($text -match '"([^"]*node(?:\.exe)?)"\s+"(%~dp0)?([^"]+\.(?:js|cjs|mjs))"\s+%\*') {
    $nodeExe = $Matches[1]
    $scriptPath = if ($Matches[2]) { Join-Path $dir $Matches[3] } else { $Matches[3] }
    if ([System.IO.File]::Exists($nodeExe) -and [System.IO.File]::Exists($scriptPath)) {
      return @{ Node = $nodeExe; Script = $scriptPath }
    }
  }
  return $null
}

function Invoke-AmdaWorkerProcess {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Executable,
    [Parameter(Mandatory = $true)]
    [string[]]$Arguments,
    [Parameter(Mandatory = $true)]
    [string]$WorkingDirectory,
    [Parameter(Mandatory = $true)]
    [ValidateSet('close', 'prompt')]
    [string]$StdinMode,
    [string]$PromptText = '',
    [int]$TimeoutSeconds = 0
  )

  $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.WorkingDirectory = $WorkingDirectory
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = $utf8NoBom
  $psi.StandardErrorEncoding = $utf8NoBom

  $shim = Resolve-AmdaDirectNodeShim $Executable
  if ($null -ne $shim) {
    $psi.FileName = $shim.Node
    [void]$psi.ArgumentList.Add($shim.Script)
    foreach ($arg in @($Arguments)) { [void]$psi.ArgumentList.Add([string]$arg) }
  } elseif ([System.IO.Path]::GetExtension($Executable) -in @('.cmd', '.bat') -and
            @($Arguments | Where-Object { $_ -match '[&|<>^()%!]' }).Count -gt 0) {
    $pwshExe = 'C:\Users\cy\AppData\Local\Microsoft\WindowsApps\pwsh.exe'
    $literals = @(@($Executable) + @($Arguments) | ForEach-Object { "'" + ([string]$_).Replace("'", "''") + "'" })
    $body = '[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); $OutputEncoding=[Console]::OutputEncoding; & ' +
      ($literals -join ' ') + '; exit $LASTEXITCODE'
    $psi.FileName = $pwshExe
    foreach ($a in @('-NoProfile', '-NonInteractive', '-EncodedCommand',
      [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($body)))) { [void]$psi.ArgumentList.Add($a) }
  } else {
    $psi.FileName = $Executable
    foreach ($arg in @($Arguments)) {
      [void]$psi.ArgumentList.Add([string]$arg)
    }
  }

  $previousConsoleOutputEncoding = [Console]::OutputEncoding
  $previousOutputEncoding = $OutputEncoding
  $process = $null
  try {
    [Console]::OutputEncoding = $utf8NoBom
    $OutputEncoding = $utf8NoBom
    $process = [System.Diagnostics.Process]::Start($psi)
    if ($null -eq $process) {
      throw "Failed to start worker process: $Executable"
    }
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()

    if ($StdinMode -eq 'prompt') {
      $writer = [System.IO.StreamWriter]::new($process.StandardInput.BaseStream, $utf8NoBom, 4096, $false)
      try {
        $writer.Write($PromptText)
        $writer.Flush()
      } finally {
        $writer.Dispose()
      }
    } else {
      $process.StandardInput.Close()
    }

    $timedOut = $false
    if ($TimeoutSeconds -gt 0) {
      $exited = $process.WaitForExit($TimeoutSeconds * 1000)
      if (-not $exited) {
        $timedOut = $true
        try { $process.Kill($true) } catch {}
        try { [void]$process.WaitForExit(5000) } catch {}
      }
    } else {
      $process.WaitForExit()
    }

    $stdOutText = $stdoutTask.GetAwaiter().GetResult()
    $stdErrText = $stderrTask.GetAwaiter().GetResult()
    $exitCode = if ($timedOut) { 124 } else { $process.ExitCode }

    return [pscustomobject]@{
      ExitCode = $exitCode
      StdOut = [string]$stdOutText
      StdErr = [string]$stdErrText
      TimedOut = $timedOut
    }
  } finally {
    if ($null -ne $process) { $process.Dispose() }
    [Console]::OutputEncoding = $previousConsoleOutputEncoding
    $OutputEncoding = $previousOutputEncoding
  }
}

function Invoke-AmdaWorker {
  param(
    [Parameter(Mandatory = $true)]
    [pscustomobject]$Selection,
    [Parameter(Mandatory = $true)]
    [string]$PromptFile,
    [Parameter(Mandatory = $true)]
    [string]$AmdaProjectDir,
    [Parameter(Mandatory = $true)]
    [string]$AmdcProjectDir,
    [Parameter(Mandatory = $true)]
    [string]$LastMessageFile,
    [Parameter(Mandatory = $true)]
    [string]$LogFile,
    [string]$ResultFile = '',
    [int]$TimeoutSeconds = 0
  )

  # A retry must never consume a successful final message or result from an earlier attempt.
  if (Test-Path -LiteralPath $LastMessageFile) { Remove-Item -LiteralPath $LastMessageFile -Force }
  if (-not [string]::IsNullOrWhiteSpace($ResultFile) -and (Test-Path -LiteralPath $ResultFile)) {
    Remove-Item -LiteralPath $ResultFile -Force
  }

  $context = [pscustomobject]@{
    Worker = $Selection.Worker
    Model = $Selection.Model
    Executable = $Selection.Executable
    PromptFile = $PromptFile
    AmdaProjectDir = $AmdaProjectDir
    AmdcProjectDir = $AmdcProjectDir
    LastMessageFile = $LastMessageFile
    LogFile = $LogFile
    ResultFile = $ResultFile
  }

  $invocation = & $Selection.Provider.BuildInvocation $context
  $promptText = if ($invocation.StdinMode -eq 'prompt') {
    Read-Utf8FileText $PromptFile
  } else { '' }

  $procResult = Invoke-AmdaWorkerProcess `
    -Executable $Selection.Executable `
    -Arguments $invocation.Arguments `
    -WorkingDirectory $invocation.WorkingDirectory `
    -StdinMode $invocation.StdinMode `
    -PromptText $promptText `
    -TimeoutSeconds $TimeoutSeconds

  [System.IO.File]::WriteAllText($LogFile, [string]$procResult.StdErr, [System.Text.UTF8Encoding]::new($false))

  if ($procResult.TimedOut) {
    if (Test-Path -LiteralPath $LastMessageFile) { Remove-Item -LiteralPath $LastMessageFile -Force }
    return [pscustomobject]@{
      Worker = $Selection.Worker
      Model = $Selection.Model
      ExitCode = 124
      FinalMessage = ''
      LogFile = $LogFile
      ResultFile = $ResultFile
      TimedOut = $true
    }
  }

  $extracted = & $Selection.Provider.ExtractFinalMessage $context $procResult
  $finalMessage = ConvertTo-SafeTrimmedString $extracted
  if ($procResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($finalMessage)) {
    [System.IO.File]::WriteAllText($LastMessageFile, $finalMessage, [System.Text.UTF8Encoding]::new($false))
  } else {
    if (Test-Path -LiteralPath $LastMessageFile) { Remove-Item -LiteralPath $LastMessageFile -Force }
    $finalMessage = ''
  }

  if ($procResult.ExitCode -eq 0 -and [string]::IsNullOrWhiteSpace($finalMessage)) {
    throw "AMDA worker '$($Selection.Worker)' exited successfully without a valid final response; AMDA completion is not verified."
  }

  return [pscustomobject]@{
    Worker = $Selection.Worker
    Model = $Selection.Model
    ExitCode = $procResult.ExitCode
    FinalMessage = $finalMessage
    LogFile = $LogFile
    ResultFile = $ResultFile
    TimedOut = $false
  }
}
