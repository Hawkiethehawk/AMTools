$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'amda-worker-adapter.ps1')

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('amda-worker-adapter-' + [guid]::NewGuid().ToString('N'))
$savedLocalAppData = $env:LOCALAPPDATA
$savedAppData = $env:APPDATA
$savedEnvWorker = $env:AMDA_WORKER
$savedEnvModel = $env:AMDA_WORKER_MODEL
$savedMode = $env:AMDA_ADAPTER_TEST_MODE
$savedConsole = [Console]::OutputEncoding
$savedOutput = $OutputEncoding

function Assert-True([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}

function Assert-Throws([scriptblock]$Action, [string]$Pattern, [string]$Message) {
  $caught = $null
  try { & $Action | Out-Null } catch { $caught = $_.Exception.Message }
  if ($null -eq $caught -or $caught -notlike $Pattern) {
    throw "$Message (actual: $caught)"
  }
}

try {
  $spaceDir = Join-Path $fixture 'path with 中文 space'
  $amdaDir = Join-Path $spaceDir 'AMDA'
  $amdcDir = Join-Path $spaceDir 'AMDC'
  $fakeLocal = Join-Path $fixture 'localappdata'
  $fakeApp = Join-Path $fixture 'appdata'
  New-Item -ItemType Directory -Force -Path $amdaDir, $amdcDir, (Join-Path $fakeLocal 'agy\bin'), (Join-Path $fakeLocal 'omp'), (Join-Path $fakeApp 'npm') | Out-Null

  $node = (Get-Command node.exe -CommandType Application | Select-Object -First 1).Source

  # --- Fake AGY CLI ---
  $fakeAgyJs = Join-Path $fixture 'fake-agy.js'
  @'
const path = require('path');
const args = process.argv.slice(2);
const fmtIdx = args.indexOf('--output-format');
const addIdx = args.indexOf('--add-dir');
const printIdx = args.indexOf('--print');
const modelIdx = args.indexOf('--model');
if (!args.includes('--dangerously-skip-permissions') ||
    !args.includes('--disable-slash-commands') ||
    fmtIdx < 0 || args[fmtIdx + 1] !== 'json' ||
    addIdx < 0 || !args[addIdx + 1].includes('AMDC') ||
    printIdx < 0 || !args[printIdx + 1].includes('prompt.txt') ||
    path.basename(process.cwd()) !== 'AMDA') {
  console.error('BAD AGY ARGS: ' + JSON.stringify({ args, cwd: process.cwd() }));
  process.exit(11);
}
// Verify stdin is closed cleanly
let stdinClosed = false;
process.stdin.on('end', () => { stdinClosed = true; });
process.stdin.resume();
setTimeout(() => {
  if (!stdinClosed) { console.error('AGY STDIN NOT CLOSED'); process.exit(12); }
  console.error('stderr AMDA_AUTOMATION_DEMO_READY must not be trusted');
  const mode = process.env.AMDA_ADAPTER_TEST_MODE;
  const modelVal = modelIdx >= 0 ? args[modelIdx + 1] : 'default';
  if (mode === 'success') {
    console.log(JSON.stringify({ status: 'SUCCESS', response: `中文AGY(${modelVal}) AMDA_AUTOMATION_DEMO_READY\n` }));
  } else if (mode === 'error-status') {
    console.log(JSON.stringify({ status: 'ERROR', response: 'AMDA_AUTOMATION_DEMO_READY', error: 'quota' }));
  } else if (mode === 'empty-response') {
    console.log(JSON.stringify({ status: 'SUCCESS', response: '   ' }));
  } else if (mode === 'failure') {
    console.log(JSON.stringify({ status: 'ERROR', response: '' }));
    process.exit(7);
  } else if (mode === 'timeout') {
    setTimeout(() => {}, 10000);
  }
}, 20);
'@ | Set-Content -LiteralPath $fakeAgyJs -Encoding utf8
  ('@"' + $node + '" "' + $fakeAgyJs + '" %*') | Set-Content -LiteralPath (Join-Path $fakeLocal 'agy\bin\agy.cmd') -Encoding ascii

  # --- Fake CODEX CLI ---
  $fakeCodexJs = Join-Path $fixture 'fake-codex.js'
  @'
const fs = require('fs');
const args = process.argv.slice(2);
let prompt = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', d => prompt += d);
process.stdin.on('end', () => {
  const outIdx = args.indexOf('--output-last-message');
  const modelIdx = args.indexOf('--model');
  if (args[0] !== 'exec' || args[args.length - 1] !== '-' ||
      !args.includes('--dangerously-bypass-approvals-and-sandbox') ||
      !args.includes('--cd') || outIdx < 0 || !prompt.includes('中文提示词')) {
    console.error('BAD CODEX ARGS OR STDIN');
    process.exit(13);
  }
  console.error('stderr AMDA_AUTOMATION_DEMO_READY must not be trusted');
  const outFile = args[outIdx + 1];
  const mode = process.env.AMDA_ADAPTER_TEST_MODE;
  const modelVal = modelIdx >= 0 ? args[modelIdx + 1] : 'default';
  if (mode === 'success') {
    fs.writeFileSync(outFile, `中文CODEX(${modelVal}) AMDA_AUTOMATION_DEMO_READY`, 'utf8');
  } else if (mode === 'empty-file') {
    fs.writeFileSync(outFile, '', 'utf8');
  } else if (mode === 'failure') {
    fs.writeFileSync(outFile, '', 'utf8');
    process.exit(8);
  }
});
'@ | Set-Content -LiteralPath $fakeCodexJs -Encoding utf8
  ('@"' + $node + '" "' + $fakeCodexJs + '" %*') | Set-Content -LiteralPath (Join-Path $fakeApp 'npm\codex.cmd') -Encoding ascii

  # --- Fake OMP CLI (explicitly hangs if stdin is NOT closed!) ---
  $fakeOmpJs = Join-Path $fixture 'fake-omp.js'
  @'
const path = require('path');
const args = process.argv.slice(2);
const modeIdx = args.indexOf('--mode');
const cwdIdx = args.indexOf('--cwd');
const addIdx = args.indexOf('--add-dir');
const modelIdx = args.indexOf('--model');
if (!args.includes('--print') || !args.includes('--no-session') || !args.includes('--no-lsp') ||
    !args.includes('--auto-approve') || modeIdx < 0 || args[modeIdx + 1] !== 'json' ||
    cwdIdx < 0 || path.basename(args[cwdIdx + 1]) !== 'AMDA' ||
    addIdx < 0 || !args[addIdx + 1].includes('AMDC') ||
    !args[args.length - 1].includes('prompt.txt')) {
  console.error('BAD OMP ARGS: ' + JSON.stringify(args));
  process.exit(14);
}
// Enforce stdin EOF contract: only proceed after stdin 'end' fires!
process.stdin.resume();
process.stdin.on('end', () => {
  console.error('stderr AMDA_AUTOMATION_DEMO_READY must not be trusted');
  const mode = process.env.AMDA_ADAPTER_TEST_MODE;
  const modelVal = modelIdx >= 0 ? args[modelIdx + 1] : 'default';
  console.log(JSON.stringify({ type: 'session', version: 3 }));
  console.log(JSON.stringify({ type: 'turn_start' }));
  if (mode === 'success') {
    console.log(JSON.stringify({
      type: 'agent_end',
      messages: [
        { role: 'user', content: [{ type: 'text', text: 'hi' }] },
        { role: 'assistant', stopReason: 'toolUse', content: [{ type: 'text', text: 'working...' }] },
        { role: 'assistant', stopReason: 'stop', content: [{ type: 'text', text: `中文OMP(${modelVal})\n` }, { type: 'text', text: 'AMDA_AUTOMATION_DEMO_READY' }] }
      ]
    }));
  } else if (mode === 'error-stop') {
    console.log(JSON.stringify({
      type: 'agent_end',
      messages: [
        { role: 'assistant', stopReason: 'error', content: [{ type: 'text', text: 'AMDA_AUTOMATION_DEMO_READY' }] }
      ]
    }));
  } else if (mode === 'failure') {
    process.exit(9);
  }
});
'@ | Set-Content -LiteralPath $fakeOmpJs -Encoding utf8
  ('@"' + $node + '" "' + $fakeOmpJs + '" %*') | Set-Content -LiteralPath (Join-Path $fakeLocal 'omp\omp.cmd') -Encoding ascii

  $env:LOCALAPPDATA = $fakeLocal
  $env:APPDATA = $fakeApp
  Remove-Item Env:AMDA_WORKER -ErrorAction SilentlyContinue
  Remove-Item Env:AMDA_WORKER_MODEL -ErrorAction SilentlyContinue

  $configFile = Join-Path $amdcDir 'amdc-config.json'
  @{
    amda = @{
      worker = 'omp'
      workerModel = 'cfg-default-model'
      models = @{
        agy = 'cfg-agy-model'
        omp = 'cfg-omp-model'
      }
    }
  } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $configFile -Encoding utf8

  # 1. Config & precedence tests: parameter > env > config > auto
  $selCfg = Resolve-AmdaWorkerConfig -ConfigFile $configFile
  Assert-True ($selCfg.Worker -eq 'omp' -and $selCfg.Source -eq 'config' -and $selCfg.Model -eq 'cfg-omp-model') 'Config precedence failed'

  $env:AMDA_WORKER = 'codex'
  $env:AMDA_WORKER_MODEL = 'env-model'
  $selEnv = Resolve-AmdaWorkerConfig -ConfigFile $configFile
  Assert-True ($selEnv.Worker -eq 'codex' -and $selEnv.Source -eq 'env' -and $selEnv.Model -eq 'env-model') 'Env precedence failed'

  $selParam = Resolve-AmdaWorkerConfig -Worker 'agy' -WorkerModel 'param-model' -ConfigFile $configFile
  Assert-True ($selParam.Worker -eq 'agy' -and $selParam.Source -eq 'parameter' -and $selParam.Model -eq 'param-model') 'Param precedence failed'

  Remove-Item Env:AMDA_WORKER -ErrorAction SilentlyContinue
  Remove-Item Env:AMDA_WORKER_MODEL -ErrorAction SilentlyContinue
  $selAuto = Resolve-AmdaWorkerConfig -Worker 'auto' -ConfigFile $configFile
  Assert-True ($selAuto.Worker -eq 'agy') 'Auto selection should prefer agy first'

  # Unknown worker fails fast without silent fallback
  Assert-Throws { Resolve-AmdaWorkerConfig -Worker 'unknown-cli' } '*Unsupported AMDA worker*' 'Unknown worker was not rejected'

  # Unavailable explicit worker fails fast (move fake omp.cmd temporarily and override PATH)
  $ompShim = Join-Path $fakeLocal 'omp\omp.cmd'
  Rename-Item -LiteralPath $ompShim -NewName 'omp.cmd.bak'
  $savedPath = $env:PATH
  $env:PATH = [System.IO.Path]::GetDirectoryName($node)
  try {
    Assert-Throws { Resolve-AmdaWorkerConfig -Worker 'omp' } '*refusing silent fallback*' 'Unavailable explicit worker was not rejected'
  } finally {
    $env:PATH = $savedPath
    Rename-Item -LiteralPath (Join-Path $fakeLocal 'omp\omp.cmd.bak') -NewName 'omp.cmd'
  }

  $promptFile = Join-Path $amdcDir 'prompt.txt'
  '中文提示词 $literal' | Set-Content -LiteralPath $promptFile -Encoding utf8
  $lastMsg = Join-Path $fixture 'last.md'
  $logFile = Join-Path $fixture 'worker.log'
  $resFile = Join-Path $fixture 'worker.result'

  # 2. AGY provider tests
  $agySel = Resolve-AmdaWorkerConfig -Worker 'agy' -WorkerModel 'agy-m1'
  $env:AMDA_ADAPTER_TEST_MODE = 'success'
  $r = Invoke-AmdaWorker -Selection $agySel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile
  Assert-True ($r.ExitCode -eq 0 -and $r.FinalMessage -eq '中文AGY(agy-m1) AMDA_AUTOMATION_DEMO_READY') 'AGY success failed'
  Assert-True (Test-Path -LiteralPath $resFile) 'AGY result file missing'
  Assert-True ((Get-Content -LiteralPath $logFile -Raw -Encoding utf8) -match 'stderr AMDA_AUTOMATION_DEMO_READY') 'AGY stderr not isolated to log'

  foreach ($badMode in @('error-status', 'empty-response')) {
    'stale AMDA_AUTOMATION_DEMO_READY' | Set-Content -LiteralPath $lastMsg -Encoding utf8
    $env:AMDA_ADAPTER_TEST_MODE = $badMode
    Assert-Throws { Invoke-AmdaWorker -Selection $agySel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile } '*without a valid final response*' "AGY $badMode not rejected"
    Assert-True (-not (Test-Path -LiteralPath $lastMsg)) "AGY stale last message retained on $badMode"
  }

  $env:AMDA_ADAPTER_TEST_MODE = 'failure'
  $rFail = Invoke-AmdaWorker -Selection $agySel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile
  Assert-True ($rFail.ExitCode -eq 7 -and $rFail.FinalMessage -eq '') 'AGY exit code not preserved'

  $env:AMDA_ADAPTER_TEST_MODE = 'timeout'
  $rTimeout = Invoke-AmdaWorker -Selection $agySel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile -TimeoutSeconds 1
  Assert-True ($rTimeout.TimedOut -and $rTimeout.ExitCode -eq 124 -and $rTimeout.FinalMessage -eq '') 'AGY timeout watchdog failed'

  # 3. CODEX provider tests (including 0-byte empty file null-safety!)
  $codexSel = Resolve-AmdaWorkerConfig -Worker 'codex' -WorkerModel 'codex-m1'
  $env:AMDA_ADAPTER_TEST_MODE = 'success'
  $rc = Invoke-AmdaWorker -Selection $codexSel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile
  Assert-True ($rc.ExitCode -eq 0 -and $rc.FinalMessage -eq '中文CODEX(codex-m1) AMDA_AUTOMATION_DEMO_READY') 'Codex success failed'

  $env:AMDA_ADAPTER_TEST_MODE = 'empty-file'
  Assert-Throws { Invoke-AmdaWorker -Selection $codexSel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile } '*without a valid final response*' 'Codex 0-byte empty file should fail cleanly without Null call error'

  $env:AMDA_ADAPTER_TEST_MODE = 'failure'
  $rcFail = Invoke-AmdaWorker -Selection $codexSel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile
  Assert-True ($rcFail.ExitCode -eq 8 -and $rcFail.FinalMessage -eq '') 'Codex exit code not preserved'

  # 4. OMP provider tests (including stdin EOF enforcement & NDJSON parsing!)
  $ompSel = Resolve-AmdaWorkerConfig -Worker 'omp' -WorkerModel 'omp-m1'
  $env:AMDA_ADAPTER_TEST_MODE = 'success'
  $ro = Invoke-AmdaWorker -Selection $ompSel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile -TimeoutSeconds 10
  Assert-True ($ro.ExitCode -eq 0 -and $ro.FinalMessage -eq "中文OMP(omp-m1)`nAMDA_AUTOMATION_DEMO_READY") "OMP success failed: $($ro.FinalMessage)"

  $env:AMDA_ADAPTER_TEST_MODE = 'error-stop'
  Assert-Throws { Invoke-AmdaWorker -Selection $ompSel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile -TimeoutSeconds 10 } '*without a valid final response*' 'OMP error stopReason was not rejected'

  $env:AMDA_ADAPTER_TEST_MODE = 'failure'
  $roFail = Invoke-AmdaWorker -Selection $ompSel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile -TimeoutSeconds 10
  Assert-True ($roFail.ExitCode -eq 9 -and $roFail.FinalMessage -eq '') 'OMP exit code not preserved'

  # 5. Extensibility test (custom provider registration)
  Register-AmdaWorkerProvider -Name 'custom-cli' -FindExecutable { return (Join-Path $fakeLocal 'agy\bin\agy.cmd') } -BuildInvocation {
    param($Context)
    return [pscustomobject]@{ Arguments = @('--dangerously-skip-permissions', '--disable-slash-commands', '--output-format', 'json', '--add-dir', $Context.AmdcProjectDir, '--print', $Context.PromptFile); WorkingDirectory = $Context.AmdaProjectDir; StdinMode = 'close' }
  } -ExtractFinalMessage {
    param($Context, $ProcessResult)
    return 'CUSTOM_OK'
  }
  $customSel = Resolve-AmdaWorkerConfig -Worker 'custom-cli'
  $env:AMDA_ADAPTER_TEST_MODE = 'success'
  $rCustom = Invoke-AmdaWorker -Selection $customSel -PromptFile $promptFile -AmdaProjectDir $amdaDir -AmdcProjectDir $amdcDir -LastMessageFile $lastMsg -LogFile $logFile -ResultFile $resFile
  Assert-True ($rCustom.ExitCode -eq 0 -and $rCustom.FinalMessage -eq 'CUSTOM_OK') 'Custom provider registration failed'

  # 6. Encoding restoration check
  Assert-True ([Console]::OutputEncoding.CodePage -eq $savedConsole.CodePage -and $OutputEncoding.CodePage -eq $savedOutput.CodePage) 'Encoding was not restored'

  'AMDA_WORKER_ADAPTER: PASS (agy/codex/omp, config precedence, fail-fast, UTF-8/spaces, stdin EOF, NDJSON/JSON parsing, timeout, custom registry, encoding restoration)'
} finally {
  $env:LOCALAPPDATA = $savedLocalAppData
  $env:APPDATA = $savedAppData
  if ($null -ne $savedEnvWorker) { $env:AMDA_WORKER = $savedEnvWorker } else { Remove-Item Env:AMDA_WORKER -ErrorAction SilentlyContinue }
  if ($null -ne $savedEnvModel) { $env:AMDA_WORKER_MODEL = $savedEnvModel } else { Remove-Item Env:AMDA_WORKER_MODEL -ErrorAction SilentlyContinue }
  if ($null -ne $savedMode) { $env:AMDA_ADAPTER_TEST_MODE = $savedMode } else { Remove-Item Env:AMDA_ADAPTER_TEST_MODE -ErrorAction SilentlyContinue }
  [Console]::OutputEncoding = $savedConsole
  $OutputEncoding = $savedOutput
  if ($fixture -and $fixture.StartsWith([IO.Path]::GetTempPath()) -and (Split-Path $fixture -Leaf) -like 'amda-worker-adapter-*') {
    Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
  }
}
