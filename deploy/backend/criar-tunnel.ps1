<#
.SYNOPSIS
    Cria (ou recupera) o acesso externo do SigeDash num servidor ja instalado: tunnel + rota + DNS
    no Cloudflare e o conector cloudflared, conferindo no fim que conectou.
.DESCRIPTION
    Para quando a instalacao terminou mas o acesso externo nao ficou pronto (endereco nao abre,
    Error 1033, tunnel inexistente ou "down"). Faz tudo sozinho, sem precisar do painel do Cloudflare:
      1. Descobre o nome da empresa no backend local (ou use -NomeCliente).
      2. Cria o tunnel "sigedash-<nome>" na API do Cloudflare - ou REAPROVEITA o existente (mesma URL).
      3. Configura a rota (endereco -> http://localhost:5000) e o DNS.
      4. Instala o conector (instalar-tunnel.ps1 desta pasta) e confere que conectou.
    Rodar de novo e seguro. Em erro, mostra a mensagem real do Cloudflare/conector.

    Precisa, na MESMA pasta: cf.json, instalar-tunnel.ps1 e (de preferencia) cloudflared.exe -
    ou seja, o pacote de instalacao extraido.
.PARAMETER NomeCliente
    Nome da empresa como cadastrado no SigeDash. Se omitido, le do backend (http://localhost:5000).
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\criar-tunnel.ps1
    powershell -ExecutionPolicy Bypass -File .\criar-tunnel.ps1 -NomeCliente "Bar Conveniencia Fabia"
#>
param(
    [string]$NomeCliente = ""
)

$ErrorActionPreference = "Stop"
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

$SCRIPT_DIR = $PSScriptRoot
$LOG_FILE   = "C:\SigeDash\criar-tunnel.log"

function Log($msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Write-Host $line
    try { New-Item -ItemType Directory -Path (Split-Path $LOG_FILE) -Force | Out-Null; Add-Content -LiteralPath $LOG_FILE $line -Encoding UTF8 } catch {}
}
function Erro($msg) {
    Write-Host ""
    Write-Host ("=" * 64) -ForegroundColor Red
    Write-Host "  O ACESSO EXTERNO NAO FICOU PRONTO" -ForegroundColor Red
    Write-Host "  $msg" -ForegroundColor Yellow
    Write-Host "  Log: $LOG_FILE  (mande ao desenvolvimento se precisar)" -ForegroundColor Yellow
    Write-Host ("=" * 64) -ForegroundColor Red
    Log "ERRO: $msg"
    exit 1
}

# Chamada a API do Cloudflare com 3 tentativas e a mensagem de erro REAL (errors[].message). No
# PowerShell 5.1 o corpo do erro fica no stream da resposta (ErrorDetails vem vazio).
function CfApi($metodo, $url, $headers, $corpo) {
    $ultimo = ""
    for ($t = 1; $t -le 3; $t++) {
        try {
            if ($corpo) { return Invoke-RestMethod $url -Method $metodo -Headers $headers -Body $corpo -TimeoutSec 30 }
            return Invoke-RestMethod $url -Method $metodo -Headers $headers -TimeoutSec 30
        } catch {
            $erroReq = $_
            $ultimo = $erroReq.Exception.Message
            $det = "" + $erroReq.ErrorDetails.Message
            if (-not $det) {
                try { $st = $erroReq.Exception.Response.GetResponseStream(); if ($st.CanSeek) { $st.Position = 0 }; $det = (New-Object System.IO.StreamReader($st)).ReadToEnd() } catch {}
            }
            if ($det) {
                try { $j = $det | ConvertFrom-Json; $m = (@($j.errors) | ForEach-Object { "$($_.code): $($_.message)" }) -join "; "; if ($m) { $ultimo = "$ultimo - Cloudflare: $m" } } catch {}
            }
            $cod = 0; try { $cod = [int]$erroReq.Exception.Response.StatusCode } catch {}
            if ($cod -ge 400 -and $cod -lt 500 -and $cod -ne 429) { break }
            if ($t -lt 3) { Start-Sleep -Seconds (3 * $t) }
        }
    }
    throw $ultimo
}

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Execute como Administrador (botao direito -> Executar como administrador)." -ForegroundColor Red
    exit 1
}

Log "=== SigeDash - Criar/recuperar acesso externo ==="

$cfPath = Join-Path $SCRIPT_DIR "cf.json"
$tunScript = Join-Path $SCRIPT_DIR "instalar-tunnel.ps1"
if (-not (Test-Path -LiteralPath $cfPath))    { Erro "cf.json nao encontrado em $SCRIPT_DIR. Rode este script de dentro da pasta do pacote de instalacao extraido." }
if (-not (Test-Path -LiteralPath $tunScript)) { Erro "instalar-tunnel.ps1 nao encontrado em $SCRIPT_DIR. Rode de dentro da pasta do pacote de instalacao extraido." }

# 1) Nome da empresa (o mesmo do cadastro -> mesmo endereco; reaproveita o tunnel se ja existir)
if ([string]::IsNullOrWhiteSpace($NomeCliente)) {
    # PS 5.1 devolve a lista JSON como UM objeto: o ForEach-Object desmembra (senao Count = 1 sempre).
    try { $emp = @(Invoke-RestMethod "http://localhost:5000/auth/empresas" -TimeoutSec 15 | ForEach-Object { $_ }) } catch { $emp = @() }
    if ($emp.Count -eq 1) { $NomeCliente = "" + $emp[0].nome }
    elseif ($emp.Count -gt 1) { Erro ("Ha mais de uma empresa neste servidor (" + (($emp | ForEach-Object { $_.nome }) -join ", ") + "). Rode com -NomeCliente ""<nome>"".") }
    else { Erro "Nao consegui ler a empresa no backend (http://localhost:5000). O backend esta rodando? (Start-Service SigeDashBackend). Ou informe -NomeCliente." }
}
Log "Empresa: $NomeCliente"

$cf = Get-Content -LiteralPath $cfPath -Raw | ConvertFrom-Json
$hd = @{ "Authorization" = "Bearer $($cf.apiToken)"; "Content-Type" = "application/json" }
$api = "https://api.cloudflare.com/client/v4"
$slug = ($NomeCliente -replace '[^a-zA-Z0-9]', '').ToLower()
if ($slug.Length -gt 20) { $slug = $slug.Substring(0, 20) }
if ($slug.Length -lt 2) { Erro "O nome '$NomeCliente' nao gera um endereco valido." }
$tunnelName = "sigedash-$slug"
$hostname   = "$slug.$($cf.dominio)"

# 2-3) Tunnel + rota + DNS
$etapa = ""
try {
    $etapa = "consultar o tunnel"
    $tunnelId = $null
    $rt = CfApi GET "$api/accounts/$($cf.accountId)/cfd_tunnel?name=$tunnelName&is_deleted=false" $hd $null
    if ($rt.result -and @($rt.result).Count -gt 0) {
        $tunnelId = @($rt.result)[0].id
        Log "Tunnel $tunnelName ja existe - reaproveitando (mesma URL)."
    } else {
        $etapa = "criar o tunnel"
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create(); $sb = New-Object byte[] 32; $rng.GetBytes($sb)
        $body = @{ name = $tunnelName; tunnel_secret = [Convert]::ToBase64String($sb); config_src = "cloudflare" } | ConvertTo-Json
        $tunnelId = (CfApi POST "$api/accounts/$($cf.accountId)/cfd_tunnel" $hd $body).result.id
        if (-not $tunnelId) { throw "o Cloudflare nao devolveu o id do tunnel" }
        Log "Tunnel criado: $tunnelName"
    }

    $etapa = "configurar a rota do tunnel"
    $ing = @{ config = @{ ingress = @(@{ hostname = $hostname; service = "http://localhost:5000" }, @{ service = "http_status:404" }) } } | ConvertTo-Json -Depth 6
    CfApi PUT "$api/accounts/$($cf.accountId)/cfd_tunnel/$tunnelId/configurations" $hd $ing | Out-Null
    Log "Rota: $hostname -> http://localhost:5000"

    $etapa = "criar o DNS"
    $dnsBody = @{ type = "CNAME"; name = $hostname; content = "$tunnelId.cfargotunnel.com"; proxied = $true; ttl = 1 } | ConvertTo-Json
    $rd = CfApi GET "$api/zones/$($cf.zoneId)/dns_records?name=$hostname" $hd $null
    if ($rd.result -and @($rd.result).Count -gt 0) { CfApi PUT "$api/zones/$($cf.zoneId)/dns_records/$(@($rd.result)[0].id)" $hd $dnsBody | Out-Null }
    else { CfApi POST "$api/zones/$($cf.zoneId)/dns_records" $hd $dnsBody | Out-Null }
    Log "DNS: $hostname"

    $etapa = "obter o token do conector"
    $token = "" + (CfApi GET "$api/accounts/$($cf.accountId)/cfd_tunnel/$tunnelId/token" $hd $null).result
    if (-not $token) { throw "o Cloudflare nao devolveu o token" }
} catch {
    Erro "Falhou ao $etapa : $($_.Exception.Message)"
}

# 4) Conector (remove o antigo de verdade, confere o token novo e o /ready local)
Log "Instalando o conector cloudflared..."
& $tunScript -TunnelToken $token
$cod = $LASTEXITCODE
if ($cod -and $cod -ne 0) {
    $ult = ""; try { $ult = ((Get-Content -LiteralPath "C:\SigeDash\Tunnel\tunnel-install.log" -Tail 4) -join " | ") } catch {}
    Erro "O conector nao subiu (codigo $cod). $ult"
}

# 5) Confirma no Cloudflare
$st = ""
for ($k = 0; $k -lt 18 -and $st -ne "healthy"; $k++) {
    try { $st = "" + (CfApi GET "$api/accounts/$($cf.accountId)/cfd_tunnel/$tunnelId" $hd $null).result.status } catch {}
    if ($st -ne "healthy") { Start-Sleep -Seconds 5 }
}
if ($st -ne "healthy" -and $st -ne "degraded") {
    Erro "O conector esta rodando mas o tunnel nao conectou (status '$st'). Causa comum: firewall bloqueando a SAIDA TCP 7844 (region1/region2.v2.argotunnel.com)."
}

$ok = $false
for ($k = 0; $k -lt 12 -and -not $ok; $k++) {
    try { Invoke-WebRequest "https://$hostname/health" -UseBasicParsing -TimeoutSec 8 | Out-Null; $ok = $true } catch { Start-Sleep -Seconds 5 }
}
Write-Host ""
Write-Host ("=" * 64) -ForegroundColor Green
Write-Host "  ACESSO EXTERNO PRONTO ($st)" -ForegroundColor Green
Write-Host "  https://$hostname" -ForegroundColor Yellow
if (-not $ok) { Write-Host "  (o endereco ainda nao respondeu daqui; teste em 1-2 minutos no celular)" -ForegroundColor DarkYellow }
Write-Host ("=" * 64) -ForegroundColor Green
Log "OK: https://$hostname ($st)"
exit 0
