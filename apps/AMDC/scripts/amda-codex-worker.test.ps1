$ErrorActionPreference = 'Stop'
$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'run_amda_after_amdc.ps1') -Raw -Encoding UTF8
$start = $source.IndexOf('  # Run the installed Codex CLI')
$end = $source.IndexOf('  $preFormalParityPassed = $false', $start)
if ($start -lt 0 -or $end -lt 0) { throw 'Codex worker block not found' }
$worker = [scriptblock]::Create($source.Substring($start, $end - $start))
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('amda-codex-' + [guid]::NewGuid().ToString('N'))
$savedAppData = $env:APPDATA
$savedMode = $env:AMDA_WORKER_TEST_MODE
$savedConsole = [Console]::OutputEncoding
$savedOutput = $OutputEncoding
try {
    New-Item -ItemType Directory -Path (Join-Path $fixture 'npm') -Force | Out-Null
    $fakeJs = Join-Path $fixture 'worker.js'
    @'
const fs = require('fs');
const args = process.argv.slice(2);
let prompt = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', data => prompt += data);
process.stdin.on('end', () => {
  if (!prompt.includes('中文输入') || args.at(-1) !== '-' ||
      args[0] !== 'exec' || !args.includes('--cd') ||
      !args.includes('--output-last-message') ||
      args[args.indexOf('--model') + 1] !== 'fixture-model') process.exit(9);
  console.log('diagnostic AMDA_AUTOMATION_DEMO_READY must not be trusted');
  const file = args[args.indexOf('--output-last-message') + 1];
  if (process.env.AMDA_WORKER_TEST_MODE === 'success')
    fs.writeFileSync(file, '中文结果 AMDA_AUTOMATION_DEMO_READY', 'utf8');
  if (process.env.AMDA_WORKER_TEST_MODE === 'failure') process.exit(7);
});
'@ | Set-Content -LiteralPath $fakeJs -Encoding utf8
    $node = (Get-Command node.exe -CommandType Application | Select-Object -First 1).Source
    ('@"' + $node + '" "' + $fakeJs + '" %*') | Set-Content -LiteralPath (Join-Path $fixture 'npm/codex.cmd') -Encoding ascii
    $env:APPDATA = $fixture
    $AmdaProjectDir = $fixture
    $PromptFile = Join-Path $fixture 'prompt.txt'
    $CodexLogFile = Join-Path $fixture 'worker.log'
    $LastMessageFile = Join-Path $fixture 'last.md'
    $CodexModel = 'fixture-model'
    '中文输入 $literal' | Set-Content -LiteralPath $PromptFile -Encoding utf8
    $env:AMDA_WORKER_TEST_MODE = 'success'
    . $worker
    if ($exitCode -ne 0 -or $finalMessage -ne '中文结果 AMDA_AUTOMATION_DEMO_READY') { throw 'UTF-8 or final-message test failed' }
    if ([Console]::OutputEncoding.CodePage -ne $savedConsole.CodePage -or $OutputEncoding.CodePage -ne $savedOutput.CodePage) { throw 'Encoding was not restored' }
    # Missing output must reject both a stale file and a marker appearing only in logs.
    $env:AMDA_WORKER_TEST_MODE = 'missing'
    $rejected = $false
    try { . $worker } catch { $rejected = $_.Exception.Message -like '*without a final-message file*' }
    if (-not $rejected -or (Test-Path -LiteralPath $LastMessageFile)) { throw 'Missing/stale final-message test failed' }
    $env:AMDA_WORKER_TEST_MODE = 'failure'
    . $worker
    if ($exitCode -ne 7 -or $finalMessage) { throw 'Worker exit code was not preserved' }
    'AMDA_CODEX_WORKER: PASS (UTF-8 stdin/final message, model, missing/stale result, exit code, encoding restoration)'
} finally {
    $env:APPDATA = $savedAppData
    $env:AMDA_WORKER_TEST_MODE = $savedMode
    [Console]::OutputEncoding = $savedConsole
    $OutputEncoding = $savedOutput
    if ($fixture -and $fixture.StartsWith([IO.Path]::GetTempPath()) -and (Split-Path $fixture -Leaf) -like 'amda-codex-*') {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
