@echo off
title SigeDash - Criar acesso externo (tunnel)
REM Atalho clicavel: cria/recupera o acesso externo do SigeDash NESTE servidor.
REM Auto-eleva para Administrador e roda o criar-tunnel.ps1 da mesma pasta.

net session >nul 2>&1
if %errorlevel% neq 0 (
  echo Solicitando privilegios de administrador...
  powershell -NoProfile -Command "Start-Process -Verb RunAs -FilePath '%~f0'"
  exit /b
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0criar-tunnel.ps1"

echo.
pause
