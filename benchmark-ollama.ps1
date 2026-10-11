
$ErrorActionPreference = "Stop"

$models = @(
    "qwen35-4b-64k:latest",
    "qwen3:4b",
    "qwen3:8b"
)

$prompt = "Explica cómo diseñarías un servicio Fastify que consulte PostgreSQL para obtener información de un terreno. Incluye separación entre rutas, servicios y repositorios, manejo de errores y un ejemplo breve de código."

$results = @()
$output = Join-Path (Get-Location) "ollama-benchmark.csv"

foreach ($model in $models) {
    Write-Host ""
    Write-Host "Probando: $model" -ForegroundColor Cyan

    $body = @{
        model = $model
        prompt = $prompt
        stream = $false
        keep_alive = "5m"
    } | ConvertTo-Json -Depth 5

    try {
        $response = Invoke-RestMethod `
            -Uri "http://127.0.0.1:11434/api/generate" `
            -Method Post `
            -ContentType "application/json" `
            -Body $body `
            -TimeoutSec 1200

        $processor = ((ollama ps |
            Select-String -SimpleMatch $model) |
            Out-String).Trim()

        $result = [PSCustomObject]@{
            Model = $model
            TotalSeconds = [math]::Round($response.total_duration / 1e9, 2)
            LoadSeconds = [math]::Round($response.load_duration / 1e9, 2)
            PromptTokens = $response.prompt_eval_count
            PromptSeconds = [math]::Round($response.prompt_eval_duration / 1e9, 2)
            PromptTokensPerSecond = if ($response.prompt_eval_duration -gt 0) {
                [math]::Round($response.prompt_eval_count * 1e9 / $response.prompt_eval_duration, 2)
            } else { 0 }
            GeneratedTokens = $response.eval_count
            GenerationSeconds = [math]::Round($response.eval_duration / 1e9, 2)
            TokensPerSecond = if ($response.eval_duration -gt 0) {
                [math]::Round($response.eval_count * 1e9 / $response.eval_duration, 2)
            } else { 0 }
            ProcessorInfo = $processor
            Status = "OK"
        }

        $results += $result

        Write-Host "Resultado: $($result.TokensPerSecond) tokens/s, $($result.TotalSeconds) segundos" -ForegroundColor Green
    }
    catch {
        Write-Warning "Error probando ${model}: $_"

        $results += [PSCustomObject]@{
            Model = $model
            TotalSeconds = $null
            LoadSeconds = $null
            PromptTokens = $null
            PromptSeconds = $null
            PromptTokensPerSecond = $null
            GeneratedTokens = $null
            GenerationSeconds = $null
            TokensPerSecond = $null
            ProcessorInfo = ""
            Status = $_.Exception.Message
        }
    }
    finally {
        ollama stop $model | Out-Null
        $results | Export-Csv -Path $output -NoTypeInformation -Encoding UTF8
    }
}

Write-Host ""
Write-Host "RESULTADOS" -ForegroundColor Cyan

$results |
    Format-Table Model, TotalSeconds, GeneratedTokens, TokensPerSecond, Status -AutoSize

Write-Host "CSV guardado en: $output"
