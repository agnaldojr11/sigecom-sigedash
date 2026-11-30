<#
.SYNOPSIS
    Liga (ou religa) um cliente JA INSTALADO a SigeDash Central.
.DESCRIPTION
    Dois usos:
      - Manual (suporte): informe -Nome (e -Cnpj). Registra na Central (idempotente - nao duplica),
        grava a URL + chave no backend e liga a telemetria.
      - Automatico (-Auto; chamado pelo watchdog a cada 5 min e pelo atualizador): so age quando a
        URL da Central do pacote (central.json) e diferente da gravada no backend - ex.: a Central
        mudou de hospedagem. Le o nome da empresa no backend. Em falha, tenta de novo so 1x por hora.
    Rode como Administrador (o watchdog/atualizador ja rodam como SYSTEM).
.EXAMPLE
    .\sincronizar-central.ps1 -Nome "Ponto Verde" -Cnpj "45.177.977/0001-17"
    .\sincronizar-central.ps1 -Auto
#>
param(
    [string]$Nome       = "",
    [string]$Cnpj       = "",
    [string]$BackendDir = "C:\SigeDash\Backend",
    [switch]$Auto
)

$ErrorActionPreference = "Continue"
$LOG     = "C:\SigeDash\central-sync.log"
$MARCA   = "C:\SigeDash\central-sync.tentativa"   # ultima tentativa automatica que falhou

function L($m) {
    $line = "$([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')) $m"
    if (-not $Auto) { Write-Host $line }
    try { Add-Content -LiteralPath $LOG -Value $line -Encoding UTF8 } catch {}
}

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if (-not $Auto) { Write-Error "Execute este script como Administrador." }
    exit 1
}

$reg = Join-Path $PSScriptRoot "registrar-central.ps1"
$cj  = Join-Path $PSScriptRoot "central.json"
$app = Join-Path $BackendDir "appsettings.Production.json"
if (-not (Test-Path -LiteralPath $reg)) { L "registrar-central.ps1 nao encontrado em $PSScriptRoot."; exit 1 }

function UrlCentralPacote() {
    try { return ("" + (Get-Content -LiteralPath $cj -Raw | ConvertFrom-Json).Url).TrimEnd('/') } catch { return "" }
}
function UrlCentralBackend() {
    try {
        $j = Get-Content -LiteralPath $app -Raw | ConvertFrom-Json
        if ($j.Central -and $j.Central.Url) { return ("" + $j.Central.Url).TrimEnd('/') }
    } catch {}
    return ""
}

if ($Auto) {
    $urlPacote = UrlCentralPacote
    if (-not $urlPacote -or -not (Test-Path -LiteralPath $app)) { exit 0 }
    $urlAtual = UrlCentralBackend
    if ($urlAtual -eq $urlPacote) {
        if (Test-Path -LiteralPath $MARCA) { try { [System.IO.File]::Delete($MARCA) } catch {} }
        exit 0
    }
    # Falhou ha menos de 1h: nao insiste a cada 5 min (Central fora do ar, sem internet...).
    if (Test-Path -LiteralPath $MARCA) {
        try { if (((Get-Date) - (Get-Item -LiteralPath $MARCA).LastWriteTime).TotalMinutes -lt 60) { exit 0 } } catch {}
    }
    # PS 5.1 devolve a lista JSON como UM objeto: o ForEach-Object desmembra.
    try { $emp = @(Invoke-RestMethod "http://localhost:5000/auth/empresas" -TimeoutSec 10 | ForEach-Object { $_ }) } catch { $emp = @() }
    if ($emp.Count -eq 0) { exit 0 }   # backend ainda subindo - tenta na proxima rodada
    $Nome = "" + $emp[0].nome
    L "Central mudou de endereco ('$urlAtual' -> '$urlPacote') - registrando '$Nome' na Central nova..."
}

if ([string]::IsNullOrWhiteSpace($Nome)) { L "Informe -Nome (ou use -Auto)."; exit 1 }

& $reg -Nome $Nome -Cnpj $Cnpj -BackendDir $BackendDir -ScriptDir $PSScriptRoot *>&1 | ForEach-Object { L ("" + $_) }

$urlPacote = UrlCentralPacote
if ($urlPacote -and (UrlCentralBackend) -eq $urlPacote) {
    if (Test-Path -LiteralPath $MARCA) { try { [System.IO.File]::Delete($MARCA) } catch {} }
    L "Concluido: '$Nome' ligado a $urlPacote. Aparece na Central (aba Frota) em ate ~3 min."
    exit 0
}
try { Set-Content -LiteralPath $MARCA -Value (Get-Date -Format s) -Encoding ASCII } catch {}
L "AVISO: o registro na Central nao foi concluido (ver acima). Nova tentativa automatica em 1h."
exit 1
