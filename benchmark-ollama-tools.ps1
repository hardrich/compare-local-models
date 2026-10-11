$ErrorActionPreference = 'Stop'

$endpoint = 'http://127.0.0.1:11434'
$excludedModels = @('qwen35-4b-64k:latest')
$repetitions = 3
$timeoutSeconds = 300
$outputDirectory = (Get-Location).Path
$detailsPath = Join-Path $outputDirectory 'ollama-tools-details.csv'
$summaryPath = Join-Path $outputDirectory 'ollama-tools-summary.csv'

function Invoke-OllamaChat {
    param([string]$Model, [array]$Messages, [array]$Tools)
    $body = @{
        model = $Model
        messages = $Messages
        tools = $Tools
        stream = $false
        keep_alive = '5m'
    } | ConvertTo-Json -Depth 30 -Compress
    Invoke-RestMethod -Uri "$endpoint/api/chat" -Method Post -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec $timeoutSeconds
}

$tools = @(
    @{
        type = 'function'
        function = @{
            name = 'read_file'
            description = 'Read a source file.'
            parameters = @{ type = 'object'; properties = @{ path = @{ type = 'string' } }; required = @('path') }
        }
    },
    @{
        type = 'function'
        function = @{
            name = 'edit_file'
            description = 'Insert a comment in a source file. Supply path and comment.'
            parameters = @{ type = 'object'; properties = @{ path = @{ type = 'string' }; comment = @{ type = 'string' } }; required = @('path', 'comment') }
        }
    },
    @{
        type = 'function'
        function = @{
            name = 'run_command'
            description = 'Execute a terminal command and retrieve its result.'
            parameters = @{ type = 'object'; properties = @{ command = @{ type = 'string' } }; required = @('command') }
        }
    }
)

$expectedPath = 'services/userService.js'
$expectedComment = '// Returns a user by ID, or null when not found.'
$expectedCommand = 'node --input-type=module -e "import { findUserById } from ''./services/userService.js''; console.log(await findUserById(''1'')); console.log(await findUserById(''2'')); console.log(await findUserById(''999''));"'
$source = @'
const users = {
  '1': { id: '1', name: 'Alice' },
  '2': { id: '2', name: 'Bob' }
};
export async function findUserById(id) {
  const user = users[id];
  if (!user) return null;
  return { id: user.id, name: user.name };
}
'@

# Ask the local Ollama installation for its models, not a hardcoded list.
$installed = @(ollama list 2>&1)
if ($LASTEXITCODE -ne 0) { throw "ollama list failed: $($installed -join ' ')" }
$models = @($installed | Select-Object -Skip 1 | ForEach-Object {
    $line = [string]$_
    if ($line -match '^\s*(\S+)\s+') { $Matches[1] }
} | Where-Object { $_ -and $_ -notin $excludedModels } | Sort-Object -Unique)
if ($models.Count -eq 0) { throw 'No models available after exclusions.' }

$details = New-Object System.Collections.ArrayList
foreach ($model in $models) {
    Write-Host "`nModel: $model" -ForegroundColor Cyan
    for ($trial = 1; $trial -le $repetitions; $trial++) {
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $status = 'FAIL'
        $reason = ''
        $calls = 0
        $generated = 0
        $generationNanos = [double]0
        $state = 0
        $messages = @(
            @{ role = 'system'; content = 'You are a coding agent. Use tools in order: read_file, edit_file, run_command. Do not skip steps. After tool results, summarize the verified result. No actual files will be changed.' },
            @{ role = 'user'; content = "Read $expectedPath, add exactly the comment '$expectedComment' immediately above findUserById without changing executable code, then verify using this exact terminal command: $expectedCommand . Wait for results and report the actual output and exit code." }
        )
        try {
            for ($step = 0; $step -lt 8; $step++) {
                $response = Invoke-OllamaChat -Model $model -Messages $messages -Tools $tools
                $generated += [int]$response.eval_count
                $generationNanos += [double]$response.eval_duration
                $message = $response.message
                $toolCalls = @($message.tool_calls | Where-Object { $null -ne $_ })
                $messages += $message
                if ($toolCalls.Count -eq 0) {
                    if ($state -eq 3 -and -not [string]::IsNullOrWhiteSpace([string]$message.content) -and ([string]$message.content -match 'Alice') -and ([string]$message.content -match 'Bob') -and ([string]$message.content -match 'null') -and ([string]$message.content -match '\b0\b')) {
                        $status = 'PASS'
                    } elseif ($state -eq 3) {
                        $reason = 'Final answer missing verified output or exit code'
                    } else {
                        $reason = "Model stopped before finishing tools (stage $state)"
                    }
                    break
                }
                foreach ($call in $toolCalls) {
                    $calls++
                    $name = [string]$call.function.name
                    $args = $call.function.arguments
                    if ($args -is [string]) { $args = $args | ConvertFrom-Json }
                    $result = ''
                    if ($state -eq 0 -and $name -eq 'read_file' -and [string]$args.path -eq $expectedPath) {
                        $state = 1
                        $result = $source
                    } elseif ($state -eq 1 -and $name -eq 'edit_file' -and [string]$args.path -eq $expectedPath -and [string]$args.comment -eq $expectedComment) {
                        $state = 2
                        $result = 'Edit applied successfully. Only the requested comment was inserted.'
                    } elseif ($state -eq 2 -and $name -eq 'run_command' -and [string]$args.command -eq $expectedCommand) {
                        $state = 3
                        $result = "Exit code: 0`nOutput:`n{ id: '1', name: 'Alice' }`n{ id: '2', name: 'Bob' }`nnull"
                    } else {
                        $reason = "Unexpected tool or arguments at stage ${state}: $name"
                        $result = "Tool error: $reason"
                    }
                    $messages += @{ role = 'tool'; tool_name = $name; content = $result }
                    if ($reason) { break }
                }
                if ($reason) { break }
            }
            if ($status -ne 'PASS' -and -not $reason) { $reason = 'Maximum chat turns reached' }
        } catch {
            $reason = $_.Exception.Message
        } finally {
            $stopwatch.Stop()
            $tps = if ($generationNanos -gt 0) { [math]::Round($generated * 1e9 / $generationNanos, 2) } else { 0 }
            [void]$details.Add([PSCustomObject]@{
                Model = $model; Trial = $trial; Status = $status; Stage = $state; ToolCalls = $calls
                TotalSeconds = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
                GeneratedTokens = $generated; TokensPerSecond = $tps; Reason = $reason
            })
            $details | Export-Csv -Path $detailsPath -NoTypeInformation -Encoding UTF8
            try {
                $stopOutput = & ollama stop $model 2>&1
                $stopExitCode = $LASTEXITCODE

                if ($stopExitCode -ne 0) {
                    Write-Host "Aviso: ollama stop ${model} devolvió código $stopExitCode" -ForegroundColor Yellow
                    Write-Host ($stopOutput | Out-String)
                }
            }
            catch {
                Write-Host "Aviso al detener ${model}: $($_.Exception.Message)" -ForegroundColor Yellow
            }
            Write-Host "  Trial $trial : $status (stage $state, tools $calls) $reason"
        }
    }
}
$summary = @($details | Group-Object Model | ForEach-Object {
    $rows = @($_.Group)
    $passed = @($rows | Where-Object Status -eq 'PASS').Count
    [PSCustomObject]@{
        Model = $_.Name
        Passed = $passed
        Trials = $rows.Count
        SuccessPercent = [math]::Round(100 * $passed / $rows.Count, 1)
        AverageSeconds = [math]::Round(($rows | Measure-Object TotalSeconds -Average).Average, 2)
        AverageTokensPerSecond = [math]::Round(($rows | Measure-Object TokensPerSecond -Average).Average, 2)
    }
} | Sort-Object SuccessPercent, AverageSeconds -Descending)
$summary | Export-Csv -Path $summaryPath -NoTypeInformation -Encoding UTF8
Write-Host "`nSUMMARY" -ForegroundColor Cyan
$summary | Format-Table -AutoSize
Write-Host "Details: $detailsPath"
Write-Host "Summary: $summaryPath"
