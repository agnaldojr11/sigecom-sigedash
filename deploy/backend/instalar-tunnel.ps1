<#
.SYNOPSIS
    Instala o Cloudflare Tunnel como Windows Service no servidor do cliente.
.DESCRIPTION
    O Cloudflare Tunnel expoe o backend local (http://localhost:5000) com HTTPS
    para o exterior, sem precisar de IP fixo ou abrir portas no roteador.

    PRE-REQUISITO: crie o tunel no painel Cloudflare antes de rodar este script.
    Veja as instrucoes no final deste arquivo (Get-Help .\instalar-tunnel.ps1 -Full).

.PARAMETER TunnelToken
    Token do tunel gerado no painel Cloudflare Zero Trust.
    Painel -> Zero Trust -> Networks -> Tunnels -> seu tunel -> Configure -> token.

.PARAMETER InstallDir
    Pasta de instalacao do cloudflared. Padrao: C:\SigeDash\Tunnel

.EXAMPLE
    .\instalar-tunnel.ps1 -TunnelToken "eyJhIjoiMT..."

.NOTES
    Como criar o tunel no Cloudflare (fazer antes de rodar o script):

    1. Acesse https://dash.cloudflare.com e crie uma conta gratuita (se nao tiver)
    2. Acesse Zero Trust -> Networks -> Tunnels -> "Create a tunnel"
    3. Escolha "Cloudflared" como conector
    4. Nome sugerido: sigedash-[nome-do-cliente]  (ex: sigedash-amaral)
    5. Em "Public Hostname":
       - Subdomain: [nome-do-cliente]  (ex: amaral)
       - Domain: seu dominio (ex: sigedash.com.br)
            OU deixe o dominio padrao *.cfargotunnel.com para um URL automatico
       - Service: HTTP  |  URL: localhost:5000
    6. Salve o tunel. Copie o token exibido na tela de instalacao.
    7. Execute este script com o token copiado.
#>
param(
    [Parameter(Mandatory)]
    [string]$TunnelToken,

    [string]$InstallDir = "C:\SigeDash\Tunnel",

    # Transporte do tunnel. "http2" (TCP 443) e o mais compativel com firewall de cliente; o padrao
    # "quic" (UDP 7844) e bloqueado/limitado em muitas redes -> tunnel "Degraded" ou Error 1033.
    # Use "" para deixar o cloudflared decidir (auto). Padrao: http2.
    [string]$Protocolo = "http2"
)

$ErrorActionPreference = "Stop"

# Windows Server antigo (2012R2/2016) usa TLS 1.0/1.1 por padrao no .NET, e o GitHub exige TLS 1.2+.
# Sem isto o download do cloudflared falha com "Could not create SSL/TLS secure channel".
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls13 } catch {}

$SVC_NAME      = "cloudflared"
$CLOUDFLARED   = Join-Path $InstallDir "cloudflared.exe"
# Versao FIXADA (testada). Com "latest" cada instalacao pegava uma versao diferente (o cloudflared
# lanca versao quase toda semana) e o comportamento mudava de um cliente para outro. O pacote ja traz
# esta versao (cloudflared.exe); o download e so a reserva.
$CLOUDFLARED_VERSAO = "2026.10.0"
$DOWNLOAD_URL  = "https://github.com/cloudflare/cloudflared/releases/download/$CLOUDFLARED_VERSAO/cloudflared-windows-amd64.exe"
$EMBUTIDO      = Join-Path $PSScriptRoot "cloudflared.exe"
$LOG_FILE      = Join-Path $InstallDir "tunnel-install.log"

function Log($msg) {
    $ts   = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "[$ts] $msg"
    Write-Host $line
    try { Add-Content $LOG_FILE $line -Encoding UTF8 } catch {}
}

# Verifica privilegio de admin
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Error "Execute este script como Administrador."
    exit 1
}

Log "=== SigeDash - Instalacao do Cloudflare Tunnel ==="
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null

# Para e remove o servico existente DE VERDADE. Reinstalacao era o caso que mais falhava: o servico
# antigo (de outro tunnel, ou instalado pelo comando do painel em outra pasta, onde o 'service
# uninstall' daqui nem roda) ficava no lugar, o 'service install' novo nao acontecia e o script via
# o servico ANTIGO "Running" e dava sucesso - conectado a um tunnel apagado.
$svc = Get-Service $SVC_NAME -ErrorAction SilentlyContinue
if ($svc) {
    Log "Servico $SVC_NAME encontrado - removendo a instalacao anterior..."
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    Stop-Service $SVC_NAME -Force -ErrorAction SilentlyContinue
    Get-Process -Name "cloudflared" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    # Exe que o servico antigo usava (pode estar em C:\Program Files (x86)\cloudflared etc.)
    $ipAntigo = "" + (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$SVC_NAME" -ErrorAction SilentlyContinue).ImagePath
    $exeAntigo = $null
    if ($ipAntigo -match '^\s*"([^"]+\.exe)"') { $exeAntigo = $Matches[1] } elseif ($ipAntigo -match '^\s*(\S+\.exe)') { $exeAntigo = $Matches[1] }
    foreach ($exe in @($exeAntigo, $CLOUDFLARED) | Where-Object { $_ } | Select-Object -Unique) {
        if (Test-Path -LiteralPath $exe) { & $exe service uninstall 2>&1 | Out-Null }
    }
    if (Get-Service $SVC_NAME -ErrorAction SilentlyContinue) { & sc.exe delete $SVC_NAME 2>&1 | Out-Null }
    for ($i = 0; $i -lt 15 -and (Get-Service $SVC_NAME -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Seconds 1 }
    $ErrorActionPreference = $prevEAP
    if (Get-Service $SVC_NAME -ErrorAction SilentlyContinue) {
        Log "ERRO: o servico $SVC_NAME antigo nao saiu ('marcado para exclusao')."
        Log "Feche a janela Servicos (services.msc) e o Gerenciador de Tarefas, ou reinicie o servidor, e rode de novo."
        exit 1
    }
    Log "Servico anterior removido."
}
# Token antigo gravado pelo cloudflared (versoes novas leem o token deste arquivo, nao do servico).
# Se ficasse, o servico novo podia subir com o token do tunnel antigo.
$TOKEN_FILE = "C:\ProgramData\cloudflared\token"
try { if (Test-Path -LiteralPath $TOKEN_FILE) { [System.IO.File]::Delete($TOKEN_FILE); Log "Token antigo do cloudflared removido." } } catch { Log "AVISO: nao consegui apagar $TOKEN_FILE ($_)." }

# Remove a chave de EventLog remanescente de instalacao anterior. Sem isso, o 'service install'
# falha com "Cannot install event logger ... registry key already exists" e o servico nao sobe
# (tunel fica inactive). 'service uninstall' NAO limpa essa chave.
$evtKey = "HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\Cloudflared"
if (Test-Path $evtKey) {
    Remove-Item $evtKey -Recurse -Force -ErrorAction SilentlyContinue
    Log "Chave de EventLog remanescente do cloudflared removida."
}

# cloudflared.exe: o do pacote (versao fixada) substitui o existente; sem ele, baixa a mesma versao.
Get-Process -Name "cloudflared" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
if (Test-Path -LiteralPath $EMBUTIDO) {
    try {
        Copy-Item -LiteralPath $EMBUTIDO -Destination $CLOUDFLARED -Force
        Log "cloudflared.exe $CLOUDFLARED_VERSAO copiado do pacote."
    } catch {
        Log "AVISO: nao consegui copiar o cloudflared.exe do pacote ($_)."
    }
}
if (-not (Test-Path -LiteralPath $CLOUDFLARED)) {
    Log "Baixando cloudflared $CLOUDFLARED_VERSAO..."
    $baixou = $false
    for ($t = 1; $t -le 3 -and -not $baixou; $t++) {
        try {
            $wc = New-Object System.Net.WebClient
            if ($wc.Proxy) { $wc.Proxy.Credentials = [System.Net.CredentialCache]::DefaultNetworkCredentials }
            $wc.DownloadFile($DOWNLOAD_URL, $CLOUDFLARED)
            $baixou = $true
        } catch {
            Log "Tentativa $t de 3 do download falhou: $($_.Exception.Message)"
            try { [System.IO.File]::Delete($CLOUDFLARED) } catch {}
            if ($t -lt 3) { Start-Sleep -Seconds (5 * $t) }
        }
    }
    if (-not $baixou) {
        Log "ERRO ao baixar o cloudflared (firewall/proxy bloqueando github.com?)."
        Log "Baixe manualmente: $DOWNLOAD_URL"
        Log "Salve como: $CLOUDFLARED e rode o instalador de novo."
        exit 1
    }
    Log "Download concluido: $CLOUDFLARED"
} else {
    Log "cloudflared.exe pronto em $CLOUDFLARED"
}

# Verifica a assinatura Authenticode do binario baixado (integridade)
$sig = Get-AuthenticodeSignature $CLOUDFLARED
if ($sig.Status -eq 'Valid') {
    Log "Assinatura verificada: $($sig.SignerCertificate.Subject)"
} elseif ($sig.Status -eq 'NotSigned' -or $sig.Status -eq 'HashMismatch') {
    Log "ERRO: assinatura invalida em cloudflared.exe ($($sig.Status)) - abortando por seguranca."
    exit 1
} else {
    Log "AVISO: nao foi possivel validar totalmente a assinatura do cloudflared ($($sig.Status)) - prosseguindo."
}

# Verifica versao
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = "Continue"
$versao = & $CLOUDFLARED --version 2>&1
$ErrorActionPreference = $prevEAP
Log "Versao: $versao"

# Instala como Windows Service com o token do tunel
Log "Instalando servico $SVC_NAME com o token do tunel..."
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = "Continue"
$resultado = & $CLOUDFLARED service install $TunnelToken 2>&1
$ErrorActionPreference = $prevEAP
Log "Resultado: $resultado"

# Verifica se o servico foi registrado
$svc = Get-Service $SVC_NAME -ErrorAction SilentlyContinue
if (-not $svc) {
    Log "ERRO: servico $SVC_NAME nao foi criado. Verifique o token e tente novamente."
    exit 1
}

# Garante que o servico usa o TOKEN NOVO, seja qual for o formato que esta versao do cloudflared
# gravou: token inline (--token X) ou arquivo (--token-file C:\ProgramData\cloudflared\token).
$regSvcT = "HKLM:\SYSTEM\CurrentControlSet\Services\$SVC_NAME"
$prevEAPt = $ErrorActionPreference; $ErrorActionPreference = "Continue"
try {
    $ipT = "" + (Get-ItemProperty -Path $regSvcT -Name ImagePath -ErrorAction Stop).ImagePath
    if ($ipT -match '--token-file[ =]+"?([^"]+?)"?(\s|$)') {
        $arqT = $Matches[1]
        $atual = ""
        try { $atual = ([System.IO.File]::ReadAllText($arqT)).Trim() } catch {}
        if ($atual -ne $TunnelToken.Trim()) {
            New-Item -ItemType Directory -Path (Split-Path $arqT) -Force | Out-Null
            [System.IO.File]::WriteAllText($arqT, $TunnelToken.Trim(), (New-Object System.Text.UTF8Encoding $false))
            Log "Arquivo de token do cloudflared corrigido para o tunnel novo."
        }
        # Arquivo com o segredo: so Administradores e SYSTEM.
        & icacls $arqT /inheritance:r /grant:r "*S-1-5-32-544:F" "*S-1-5-18:F" 2>&1 | Out-Null
    } elseif ($ipT -match '--token[ =]+(\S+)') {
        if ($Matches[1].Trim('"') -ne $TunnelToken.Trim()) {
            Set-ItemProperty -Path $regSvcT -Name ImagePath -Value ($ipT -replace '--token[ =]+\S+', ("--token " + $TunnelToken.Trim()))
            Log "Token do servico cloudflared corrigido para o tunnel novo."
        }
    } else {
        Log "AVISO: formato do servico cloudflared nao reconhecido - token nao conferido."
    }
} catch { Log "AVISO: nao consegui conferir o token do servico cloudflared ($_)." }
$ErrorActionPreference = $prevEAPt

# Forca o transporte do tunnel (HTTP/2 em TCP 443 por padrao) ANTES de iniciar o servico.
# Muitos firewalls de cliente bloqueiam/limitam o QUIC (UDP 7844), causando tunnel "Degraded"
# (nem todas as 4 conexoes sobem) ou Error 1033 (nenhuma sobe). Injetamos "--protocol http2"
# DIRETO no comando do servico (ImagePath) - garantido, sem depender de variavel de ambiente.
if (-not [string]::IsNullOrWhiteSpace($Protocolo)) {
    $regSvc = "HKLM:\SYSTEM\CurrentControlSet\Services\$SVC_NAME"
    $prevEAP = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    try {
        $ip = (Get-ItemProperty -Path $regSvc -Name ImagePath -ErrorAction Stop).ImagePath
        if ($ip -match '--protocol') {
            Log "Servico ja define --protocol; mantido."
        } elseif ($ip -match 'tunnel\s+run') {
            $novo = [regex]::Replace($ip, '(tunnel\s+run)', "`$1 --protocol $Protocolo")
            Set-ItemProperty -Path $regSvc -Name ImagePath -Value $novo
            Log "Transporte do tunnel fixado em '$Protocolo' (TCP 443) no comando do servico."
        } else {
            Log "AVISO: 'tunnel run' nao encontrado no ImagePath - protocolo nao fixado."
        }
    } catch { Log "AVISO: nao consegui fixar o protocolo do tunnel ($_)." }
    $ErrorActionPreference = $prevEAP
}

# Inicia o servico
Log "Iniciando servico $SVC_NAME..."
Start-Service $SVC_NAME -ErrorAction SilentlyContinue
Start-Sleep -Seconds 5

$svc = Get-Service $SVC_NAME
Log "Status do servico: $($svc.Status)"

if ($svc.Status -ne "Running") {
    Log "AVISO: servico nao esta em Running. Verifique o Event Viewer -> Logs do Windows -> Aplicativo"
    Log "Erro comum: token invalido ou expirado. Gere um novo token no painel Cloudflare."
    exit 1
}

# "Running" nao basta: confirma que o conector CONECTOU ao Cloudflare pelo endpoint local /ready do
# cloudflared (200 = conectado, 503 = nao conectou). Funciona tambem com token colado manualmente.
$ready = $null
for ($k = 0; $k -lt 24 -and $ready -ne 200; $k++) {   # ate ~2 min
    foreach ($porta in 20241..20245) {
        try {
            $rr = Invoke-WebRequest "http://127.0.0.1:$porta/ready" -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
            $ready = [int]$rr.StatusCode; break
        } catch {
            if ($_.Exception.Response) { $ready = [int]$_.Exception.Response.StatusCode; break }
        }
    }
    if ($ready -ne 200) { Start-Sleep -Seconds 5 }
}
if ($ready -eq 200) {
    Log "Conector conectado ao Cloudflare (/ready = 200)."
} elseif ($ready -eq 503) {
    Log "ERRO: o servico cloudflared esta rodando mas NAO conectou ao Cloudflare (/ready = 503)."
    Log "Causas: firewall bloqueando a SAIDA TCP 7844 (region1/region2.v2.argotunnel.com) ou token de um tunnel apagado/errado."
    exit 3
} else {
    Log "AVISO: nao consegui consultar o estado local do conector (/ready) - a conexao sera conferida pelo instalador."
}

# Configura startup automatico
Set-Service $SVC_NAME -StartupType Automatic | Out-Null
Log "Startup automatico configurado."

# Auto-restart em falha: se o cloudflared cair (processo morre), o Windows reinicia o servico.
# Evita que o acesso externo fique fora do ar (Cloudflare Error 1033) ate alguem reiniciar a maquina.
# reset= 86400 (zera a contagem a cada 24h); restart apos 5s, 15s e depois 60s.
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = "Continue"
& sc.exe failure $SVC_NAME reset= 86400 actions= restart/5000/restart/15000/restart/60000 | Out-Null
# Dispara as acoes de recuperacao tambem quando o servico PARA com erro (nao so quando "crasha").
& sc.exe failureflag $SVC_NAME 1 | Out-Null
$ErrorActionPreference = $prevEAP
Log "Auto-restart em falha configurado (recuperacao do tunnel)."

# Resumo
Log ""
Log "=== Cloudflare Tunnel instalado! ==="
Log "Servico : $SVC_NAME (automatico)"
Log ""
Log "A URL publica do cliente esta no painel Cloudflare:"
Log "  Zero Trust -> Networks -> Tunnels -> seu tunel -> Public Hostnames"
Log ""
Log "Compartilhe essa URL com o cliente para acesso ao SigeDash."
Log "Exemplo: https://amaral.sigedash.com.br"
Log ""
Log "IMPORTANTE: o acesso so funciona enquanto o servidor do cliente estiver"
Log "ligado e com internet ativa."
# Sucesso explicito: o orquestrador decide pelo $LASTEXITCODE, que senao seria o do ultimo
# comando nativo executado aqui (ex.: icacls/psql), gerando falso "falhou com codigo N".
exit 0
