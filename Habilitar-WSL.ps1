#Requires -Version 5.1
<#
.SYNOPSIS
    Habilita y actualiza WSL a nivel de equipo en Windows 11 26H2.

.DESCRIPTION
    Pensado para portatiles gestionados con Intune donde los usuarios no son
    administradores. Se ejecuta desde Windows PowerShell ISE (x64) como
    administrador usando credenciales LAPS.

    Activa las caracteristicas de sistema necesarias, verifica el arranque del
    hipervisor e instala el ultimo paquete MSI oficial de WSL desde GitHub
    (con respaldo a "wsl --update --web-download" o MSI offline). No instala
    ninguna distribucion dentro del perfil LAPS.

.PARAMETER MsiPath
    Ruta a un instalador MSI local de WSL para entornos sin salida a GitHub.

.PARAMETER MsiUrl
    URL directa a un MSI concreto de GitHub si se quiere fijar version.

.PARAMETER KeepMsi
    Mantiene el archivo MSI descargado tras completar la instalacion.

.PARAMETER SkipWslUpdate
    Solo habilita caracteristicas de Windows e hipervisor, sin tocar el MSI.

.PARAMETER AutoRestart
    Reinicia sin preguntar si queda un reinicio pendiente.

.PARAMETER SkipRestartPrompt
    No pregunta por reiniciar al terminar.

.EXAMPLE
    & '.\Habilitar-WSL.ps1'
    Habilita WSL e instala la ultima release MSI desde GitHub.

.EXAMPLE
    & '.\Habilitar-WSL.ps1' -MsiUrl "https://github.com/microsoft/WSL/releases/download/3.0.5/wsl.3.0.5.0.x64.msi"
    Habilita WSL e instala una version MSI concreta desde GitHub.

.EXAMPLE
    & '.\Habilitar-WSL.ps1' -MsiPath "C:\Temp\wsl.3.0.5.0.x64.msi"
    Habilita WSL usando un instalador MSI local.

.NOTES
    Nombre:   Habilitar-WSL.ps1
    Autor:    Alejandro Suarez (@alexsf93)
    Version:  1.0
#>

[CmdletBinding()]
param(
    [string]$MsiPath = '',
    [string]$MsiUrl = '',
    [switch]$KeepMsi,
    [switch]$SkipWslUpdate,
    [switch]$AutoRestart,
    [switch]$SkipRestartPrompt
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Log {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )

    $color = switch ($Level) {
        'OK'    { 'Green' }
        'WARN'  { 'Yellow' }
        'ERROR' { 'Red' }
        default { 'Gray' }
    }

    $hora = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Write-Host "[$hora] [$Level] $Message" -ForegroundColor $color
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-ReinicioPendiente {
    $cbs = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
    $wu  = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    return (Test-Path $cbs) -or (Test-Path $wu)
}

function Get-HypervisorLaunchType {
    $eapAnterior = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = 0
        # bcdedit mantiene nombres y valores en ingles aunque Windows este en castellano
        $salida = & "$env:SystemRoot\System32\bcdedit.exe" /enum '{current}' 2>&1
        if ($LASTEXITCODE -ne 0) { return $null }

        foreach ($linea in $salida) {
            if ($null -ne $linea -and $linea.ToString() -match '^\s*hypervisorlaunchtype\s+(\S+)\s*$') {
                return $Matches[1]
            }
        }
        return 'NoDefinido'
    }
    catch {
        return $null
    }
    finally {
        $ErrorActionPreference = $eapAnterior
    }
}

function Set-HypervisorAuto {
    $eapAnterior = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = 0
        $salida = & "$env:SystemRoot\System32\bcdedit.exe" /set hypervisorlaunchtype auto 2>&1 |
            ForEach-Object { if ($null -ne $_) { $_.ToString().Trim() } } |
            Where-Object { $_ -ne '' }

        return [PSCustomObject]@{
            ExitCode = $LASTEXITCODE
            Output   = ($salida -join ' ')
        }
    }
    catch {
        return [PSCustomObject]@{
            ExitCode = -1
            Output   = $_.Exception.Message
        }
    }
    finally {
        $ErrorActionPreference = $eapAnterior
    }
}

function Invoke-Wsl {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    $wslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
    $utf8Anterior = $env:WSL_UTF8
    $eapAnterior = $ErrorActionPreference

    try {
        # Fuerza salida UTF-8 para evitar caracteres nulos (UTF-16LE) en PowerShell ISE
        $env:WSL_UTF8 = '1'
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = 0
        $salida = & $wslExe @Arguments 2>&1 |
            ForEach-Object { if ($null -ne $_) { $_.ToString().Replace("`0", '').TrimEnd() } } |
            Where-Object { $_ -ne '' }

        return [PSCustomObject]@{
            ExitCode = $LASTEXITCODE
            Output   = ($salida -join [Environment]::NewLine)
        }
    }
    finally {
        $ErrorActionPreference = $eapAnterior
        if ($null -eq $utf8Anterior) {
            Remove-Item 'Env:\WSL_UTF8' -ErrorAction SilentlyContinue
        }
        else {
            $env:WSL_UTF8 = $utf8Anterior
        }
    }
}

function Enable-FeatureSiFalta {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Nombre
    )

    $feature = Get-WindowsOptionalFeature -Online -FeatureName $Nombre -ErrorAction Stop
    if ($null -eq $feature) {
        throw "La caracteristica '$Nombre' no existe en esta imagen de Windows."
    }

    switch ($feature.State.ToString()) {
        'Enabled' {
            Write-Log "$Nombre ya estaba habilitada." -Level OK
            return [PSCustomObject]@{ Feature = $Nombre; Estado = 'Ya habilitada'; Reinicio = $false }
        }
        'EnablePending' {
            Write-Log "$Nombre pendiente de reinicio." -Level WARN
            return [PSCustomObject]@{ Feature = $Nombre; Estado = 'Pendiente de reinicio'; Reinicio = $true }
        }
        'DisablePending' {
            throw "$Nombre tiene una deshabilitacion pendiente. Reinicia el equipo y vuelve a lanzar el script."
        }
        default {
            Write-Log "Habilitando $Nombre..."
            $res = Enable-WindowsOptionalFeature -Online -FeatureName $Nombre -All -NoRestart -ErrorAction Stop
            Write-Log "$Nombre habilitada." -Level OK
            return [PSCustomObject]@{ Feature = $Nombre; Estado = 'Habilitada ahora'; Reinicio = [bool]$res.RestartNeeded }
        }
    }
}

function Enable-Tls12 {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
    catch {
        # El equipo ya negocia TLS superior por politica
    }
}

function Get-WslLatestMsi {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Arquitectura
    )

    Enable-Tls12
    $patron = if ($Arquitectura -ieq 'ARM64') { '*.arm64.msi' } else { '*.x64.msi' }
    $headers = @{
        'User-Agent' = 'WSL-Intune-Setup'
        'Accept'     = 'application/vnd.github+json'
    }

    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/microsoft/WSL/releases/latest' -Headers $headers -TimeoutSec 30 -ErrorAction Stop
    if ($null -eq $release -or $null -eq $release.PSObject.Properties['assets']) {
        throw 'La respuesta de la API de GitHub no contiene assets.'
    }

    $asset = $release.assets | Where-Object { $_.name -like $patron } | Select-Object -First 1
    if ($null -eq $asset) {
        throw "No se encontro $patron en la release $($release.tag_name)."
    }

    return [PSCustomObject]@{
        Tag  = [string]$release.tag_name
        Name = [string]$asset.name
        Url  = [string]$asset.browser_download_url
    }
}

function Test-FirmaMicrosoft {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RutaArchivo
    )

    $firma = Get-AuthenticodeSignature -FilePath $RutaArchivo -ErrorAction Stop
    if ($firma.Status -ne 'Valid') {
        throw "Firma digital no valida ($($firma.Status)) en $RutaArchivo"
    }

    $firmante = if ($null -ne $firma.SignerCertificate) { [string]$firma.SignerCertificate.Subject } else { '' }
    if ($firmante -notmatch 'Microsoft') {
        throw "El MSI no esta firmado por Microsoft ($firmante)."
    }

    Write-Log 'Firma digital de Microsoft correcta.' -Level OK
}

function Install-WslMsi {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RutaMsi,

        [Parameter(Mandatory = $true)]
        [string]$DirLogs
    )

    $logMsi = Join-Path $DirLogs "WSL_MSI_$($env:COMPUTERNAME)_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
    $argumentos = @('/i', "`"$RutaMsi`"", '/qn', '/norestart', '/l*v', "`"$logMsi`"")

    Write-Log "Instalando MSI: $RutaMsi"
    Write-Log "Log MSI: $logMsi"

    $proc = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList $argumentos -Wait -PassThru -NoNewWindow
    return [PSCustomObject]@{
        ExitCode = [int]$proc.ExitCode
        LogPath  = $logMsi
    }
}

# Inicio
$dirLogs = 'C:\ProgramData\WSL-Setup\Logs'
$dirDescargas = 'C:\ProgramData\WSL-Setup\Downloads'
$logTrans = ''
$transcripcionActiva = $false
$requiereReinicio = $false
$conAvisos = $false
$estadoFeatures = @()
$estadoHipervisor = 'No evaluado'
$estadoWsl = 'No evaluado'
$codigoSalida = 0

try {
    if (-not (Test-Admin)) {
        Write-Host ''
        Write-Host '[ERROR] Ejecuta Windows PowerShell ISE como administrador con credenciales LAPS.' -ForegroundColor Red
        Write-Host ''
        $codigoSalida = 1
        return
    }

    if (-not (Test-Path $dirLogs)) {
        New-Item -Path $dirLogs -ItemType Directory -Force | Out-Null
    }

    $logTrans = Join-Path $dirLogs "Habilitar-WSL_$($env:COMPUTERNAME)_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
    try {
        Start-Transcript -Path $logTrans -Append -ErrorAction Stop | Out-Null
        $transcripcionActiva = $true
    }
    catch {
        Write-Log "No se pudo iniciar transcripcion en ${logTrans}: $($_.Exception.Message)" -Level WARN
    }

    Write-Host ''
    Write-Host 'Habilitacion de WSL - Windows 11 26H2 (Intune / LAPS)' -ForegroundColor Cyan
    Write-Host '-----------------------------------------------------' -ForegroundColor Cyan

    # 1. Comprobaciones del equipo
    if (-not [Environment]::Is64BitProcess) {
        throw 'Estas en PowerShell ISE (x86). Abre "Windows PowerShell ISE" de 64 bits como administrador.'
    }

    $cuenta = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $build = [int]$cv.CurrentBuild
    $ubr = if ($null -ne $cv.PSObject.Properties['UBR']) { $cv.UBR } else { 0 }
    $displayVersion = if ($null -ne $cv.PSObject.Properties['DisplayVersion']) { $cv.DisplayVersion } else { 'Desconocida' }

    Write-Log "Equipo: $env:COMPUTERNAME | Cuenta: $cuenta | PS $($PSVersionTable.PSVersion)"
    Write-Log "SO: $($os.Caption) $displayVersion ($build.$ubr) | $($os.OSArchitecture)"
    Write-Log "Log: $logTrans"

    if ($build -lt 22000) {
        throw "Script preparado para Windows 11 (build >= 22000). Detectada: $build."
    }
    elseif ($displayVersion -ne '26H2' -and $build -lt 26300) {
        Write-Log "Detectado Windows 11 $displayVersion (no es 26H2), se continua igualmente." -Level WARN
        $conAvisos = $true
    }

    if (-not [string]::IsNullOrWhiteSpace($MsiPath)) {
        if (-not (Test-Path $MsiPath -PathType Leaf)) {
            throw "No existe el MSI indicado en -MsiPath: $MsiPath"
        }
        $MsiPath = (Resolve-Path $MsiPath).Path
    }

    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    $cpus = @(Get-CimInstance Win32_Processor -ErrorAction Stop)
    $vtBios = $false
    foreach ($cpu in $cpus) {
        if ($cpu.PSObject.Properties['VirtualizationFirmwareEnabled'] -and $cpu.VirtualizationFirmwareEnabled) {
            $vtBios = $true
        }
    }

    # Si VBS o Hyper-V ya estan activos, HypervisorPresent es true aunque WMI marque VT en false
    if ($cs.HypervisorPresent) {
        Write-Log 'Hipervisor activo detectado.' -Level OK
    }
    elseif ($vtBios) {
        Write-Log 'Virtualizacion en BIOS/UEFI habilitada.' -Level OK
    }
    else {
        Write-Log 'No se pudo confirmar Intel VT-x / AMD-V en BIOS/UEFI. Revisalo si WSL 2 falla tras reiniciar.' -Level WARN
        $conAvisos = $true
    }

    if (Test-ReinicioPendiente) {
        Write-Log 'El equipo ya tenia un reinicio pendiente de Windows Update/CBS.' -Level WARN
        $requiereReinicio = $true
        $conAvisos = $true
    }

    # 2. Caracteristicas de Windows (aplican a todos los usuarios)
    Write-Host ''
    Write-Log 'Comprobando caracteristicas opcionales de Windows...'
    foreach ($nombre in @('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform')) {
        $res = Enable-FeatureSiFalta -Nombre $nombre
        $estadoFeatures += $res
        if ($res.Reinicio) {
            $requiereReinicio = $true
        }
    }

    # 3. Arranque del hipervisor en BCD
    Write-Host ''
    $launchType = Get-HypervisorLaunchType
    if ($null -eq $launchType) {
        Write-Log 'No se pudo consultar hypervisorlaunchtype con bcdedit.' -Level WARN
        $estadoHipervisor = 'No verificado'
        $conAvisos = $true
    }
    elseif ($launchType -ieq 'Auto') {
        Write-Log 'hypervisorlaunchtype ya esta en Auto.' -Level OK
        $estadoHipervisor = 'Auto'
    }
    else {
        Write-Log "hypervisorlaunchtype esta en '$launchType'. Cambiando a Auto..."
        $bcdRes = Set-HypervisorAuto
        if ($bcdRes.ExitCode -eq 0) {
            Write-Log 'hypervisorlaunchtype ajustado a Auto.' -Level OK
            $estadoHipervisor = 'Ajustado a Auto'
            $requiereReinicio = $true
        }
        else {
            Write-Log "Error al ajustar hypervisorlaunchtype: $($bcdRes.Output)" -Level WARN
            $estadoHipervisor = 'Error'
            $conAvisos = $true
        }
    }

    # 4. Instalacion o actualizacion del motor WSL a nivel de sistema
    Write-Host ''
    $wslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
    $arch = if ($env:PROCESSOR_ARCHITECTURE -ieq 'ARM64' -or $os.OSArchitecture -match 'ARM64') { 'ARM64' } else { 'x64' }
    $msiObjetivo = ''
    $msiDescargado = $false
    $origenMsi = ''

    if ($SkipWslUpdate) {
        Write-Log 'Actualizacion de WSL omitida por parametro.'
        $estadoWsl = 'Omitido'
    }
    else {
        # Cierra instancias previas para evitar bloqueos al reemplazar el MSI
        if (Test-Path $wslExe) {
            $null = Invoke-Wsl -Arguments @('--shutdown')
        }

        if (-not [string]::IsNullOrWhiteSpace($MsiPath)) {
            $msiObjetivo = $MsiPath
            $origenMsi = 'MSI local'
        }
        else {
            try {
                if (-not [string]::IsNullOrWhiteSpace($MsiUrl)) {
                    $urlDescarga = $MsiUrl.Trim()
                    $nombreArchivo = [IO.Path]::GetFileName(([Uri]$urlDescarga).AbsolutePath)
                    if ([string]::IsNullOrWhiteSpace($nombreArchivo) -or ($nombreArchivo -notlike '*.msi')) {
                        $nombreArchivo = "wsl.fijo.$arch.msi"
                    }
                    $origenMsi = 'GitHub (URL fija)'
                }
                else {
                    Write-Log "Buscando ultima release de WSL ($arch) en GitHub..."
                    $asset = Get-WslLatestMsi -Arquitectura $arch
                    $urlDescarga = $asset.Url
                    $nombreArchivo = $asset.Name
                    $origenMsi = "GitHub ($($asset.Tag))"
                    Write-Log "Release detectada: $($asset.Tag) -> $nombreArchivo" -Level OK
                }

                if (-not (Test-Path $dirDescargas)) {
                    New-Item -Path $dirDescargas -ItemType Directory -Force | Out-Null
                }

                $rutaDestino = Join-Path $dirDescargas $nombreArchivo
                Write-Log "Descargando $urlDescarga..."

                Enable-Tls12
                $progresoAnterior = $ProgressPreference
                try {
                    # Sin barra de progreso, Invoke-WebRequest es mucho mas rapido en PS 5.1 / ISE
                    $ProgressPreference = 'SilentlyContinue'
                    Invoke-WebRequest -Uri $urlDescarga -OutFile $rutaDestino -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
                }
                finally {
                    $ProgressPreference = $progresoAnterior
                }

                $tamano = (Get-Item $rutaDestino -ErrorAction Stop).Length
                if ($tamano -lt 1048576) {
                    throw "Archivo demasiado pequeno ($tamano bytes), posible bloqueo de proxy o error HTML."
                }

                Write-Log "Descarga completada ($([math]::Round($tamano / 1MB, 1)) MB)." -Level OK
                Test-FirmaMicrosoft -RutaArchivo $rutaDestino

                $msiObjetivo = $rutaDestino
                $msiDescargado = $true
            }
            catch {
                Write-Log "Fallo la descarga o validacion desde GitHub: $($_.Exception.Message)" -Level WARN
                Write-Log 'Probando respaldo con "wsl --update --web-download"...' -Level WARN
                $conAvisos = $true
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($msiObjetivo)) {
            $msiRes = Install-WslMsi -RutaMsi $msiObjetivo -DirLogs $dirLogs

            switch ($msiRes.ExitCode) {
                0 {
                    Write-Log "MSI instalado ($origenMsi)." -Level OK
                    $estadoWsl = "Instalado - $origenMsi"
                }
                3010 {
                    Write-Log "MSI instalado ($origenMsi). Requiere reinicio." -Level OK
                    $estadoWsl = "Instalado (reinicio pendiente) - $origenMsi"
                    $requiereReinicio = $true
                }
                1641 {
                    Write-Log "MSI instalado ($origenMsi). Reinicio solicitado por el instalador." -Level OK
                    $estadoWsl = "Instalado (reinicio pendiente) - $origenMsi"
                    $requiereReinicio = $true
                }
                1618 {
                    Write-Log 'Otra instalacion MSI esta en curso (codigo 1618). Reintenta en unos minutos.' -Level WARN
                    $estadoWsl = 'Error MSI 1618'
                    $conAvisos = $true
                }
                default {
                    Write-Log "msiexec devolvio codigo $($msiRes.ExitCode). Revisa $($msiRes.LogPath)" -Level WARN
                    $estadoWsl = "Error MSI ($($msiRes.ExitCode))"
                    $conAvisos = $true
                }
            }

            if ($msiDescargado -and -not $KeepMsi -and ($msiRes.ExitCode -in @(0, 3010, 1641))) {
                try {
                    Remove-Item $msiObjetivo -Force -ErrorAction Stop
                }
                catch {
                    Write-Log "No se pudo borrar el MSI temporal ($msiObjetivo): $($_.Exception.Message)" -Level WARN
                }
            }
        }
        elseif (-not (Test-Path $wslExe)) {
            Write-Log 'No se encontro wsl.exe antes de reiniciar. Reinicia y relanza el script o usa -MsiPath.' -Level WARN
            $estadoWsl = 'Pendiente tras reinicio'
            $conAvisos = $true
        }
        else {
            $upd = Invoke-Wsl -Arguments @('--update', '--web-download')
            if ($upd.Output) {
                Write-Log "wsl.exe:`n$($upd.Output)"
            }

            if ($upd.ExitCode -eq 0) {
                Write-Log 'WSL actualizado con --web-download.' -Level OK
                $estadoWsl = 'Actualizado (--web-download)'
            }
            else {
                Write-Log "Fallo 'wsl --update --web-download' (codigo $($upd.ExitCode)). Usa -MsiPath o despliega el MSI por Intune." -Level WARN
                $estadoWsl = "Error ($($upd.ExitCode))"
                $conAvisos = $true
            }
        }
    }

    if (Test-Path $wslExe) {
        $ver = Invoke-Wsl -Arguments @('--version')
        if ($ver.ExitCode -eq 0 -and $ver.Output) {
            Write-Log "Version instalada:`n$($ver.Output)"
        }
    }

    # 5. Resumen
    Write-Host ''
    Write-Host 'Resumen' -ForegroundColor Cyan
    Write-Host '-------' -ForegroundColor Cyan
    foreach ($f in $estadoFeatures) {
        Write-Host "  $($f.Feature): $($f.Estado)"
    }
    Write-Host "  Hipervisor BCD: $estadoHipervisor"
    Write-Host "  Motor WSL: $estadoWsl"
    Write-Host "  Reinicio pendiente: $(if ($requiereReinicio) { 'SI' } else { 'NO' })"
    Write-Host "  Log: $logTrans"
    Write-Host ''
    # No se instalan distros aqui para no registrarlas en la cuenta LAPS
    Write-Host 'Nota: no instales distros en esta sesion LAPS. Tras reiniciar, el usuario estandar' -ForegroundColor Yellow
    Write-Host 'puede validar con "wsl --status" y registrar su distro en su propio perfil.' -ForegroundColor Yellow
    Write-Host ''

    if ($conAvisos) {
        Write-Log 'Finalizado con avisos. Revisa los mensajes anteriores.' -Level WARN
    }
    else {
        Write-Log 'Finalizado sin errores.' -Level OK
    }

    if ($requiereReinicio) {
        if ($AutoRestart) {
            Write-Log 'Reiniciando equipo...' -Level WARN
            Restart-Computer -Force
        }
        elseif (-not $SkipRestartPrompt -and [Environment]::UserInteractive) {
            $resp = Read-Host 'Reiniciar ahora para aplicar los cambios? (S/N)'
            if ($resp -match '^(s|si|y|yes)$') {
                Restart-Computer -Force
            }
            else {
                Write-Log 'Reinicio pospuesto. Recuerda reiniciar antes de que el usuario use WSL.' -Level WARN
            }
        }
    }
}
catch {
    Write-Log "Error: $($_.Exception.Message)" -Level ERROR
    if ($_.InvocationInfo -and $_.InvocationInfo.ScriptLineNumber) {
        Write-Log "Linea $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())" -Level ERROR
    }
    $codigoSalida = 1
}
finally {
    if ($transcripcionActiva) {
        try { Stop-Transcript | Out-Null } catch { }
    }
}

if ($codigoSalida -ne 0) {
    exit $codigoSalida
}
