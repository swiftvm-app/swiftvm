# Sets up a new Windows machine as the image that GitHub jobs run in copies of. SwiftVM runs this as SYSTEM,
# with what it installs next to it.
param(
    # The account that the jobs run as.
    [Parameter(Mandatory = $true)][string]$Account,
    [Parameter(Mandatory = $true)][string]$Git,
    [Parameter(Mandatory = $true)][string]$PowerShell,
    # The installer of Visual Studio Build Tools, whose licence the person has accepted.
    [string]$BuildTools
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-Location -LiteralPath $PSScriptRoot

function Set-Number([string]$Key, [string]$Name, [int]$Value) {
    if (-not (Test-Path $Key)) { New-Item -Path $Key -Force | Out-Null }
    New-ItemProperty -Path $Key -Name $Name -Value $Value -PropertyType DWord -Force | Out-Null
}

function Install([string]$File, [string[]]$Arguments) {
    $process = Start-Process -FilePath (Join-Path $PSScriptRoot $File) -ArgumentList $Arguments -Wait -PassThru
    # 3010 is done as well, once Windows has started again, which each copy does.
    if ($process.ExitCode -notin 0, 3010) { throw "$File ended with status $($process.ExitCode)" }
}

function Install-Image {
    # Windows doesn't update itself under a job, and an update can't be in the way of shutting down.
    Set-Number 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' NoAutoUpdate 1
    Set-Number 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' LongPathsEnabled 1
    Set-Number 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization' NoLockScreen 1
    # Jobs have all of an administrator's rights, as they do on GitHub's own machines. There is nobody to
    # ask before they use them.
    Set-Number 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' EnableLUA 0
    # Scanning the files of a build makes it several times slower.
    Add-MpPreference -ExclusionPath (Join-Path $env:SystemDrive "Users\$Account\swiftvm-runner")

    # Windows fetches root certificates when it needs them. Tools that read its store themselves don't.
    & certutil.exe -generateSSTFromWU (Join-Path $PSScriptRoot 'roots.sst') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "certutil.exe ended with status $LASTEXITCODE" }
    Import-Certificate -FilePath (Join-Path $PSScriptRoot 'roots.sst') -CertStoreLocation Cert:\LocalMachine\Root | Out-Null

    Install $Git '/VERYSILENT', '/NORESTART', '/NOCANCEL', '/SP-', '/SUPPRESSMSGBOXES'
    $gitFolder = Join-Path $env:ProgramFiles 'Git'
    & (Join-Path $gitFolder 'cmd\git.exe') config --system core.longpaths true
    if ($LASTEXITCODE -ne 0) { throw "git.exe ended with status $LASTEXITCODE" }

    $pwshFolder = Join-Path $env:ProgramFiles 'PowerShell\7'
    New-Item -ItemType Directory -Force -Path $pwshFolder | Out-Null
    & tar.exe -xf $PowerShell -C $pwshFolder
    if ($LASTEXITCODE -ne 0) { throw "tar.exe ended with status $LASTEXITCODE" }

    # Git's bash comes before the one in System32, which only starts Linux.
    $path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    [Environment]::SetEnvironmentVariable('Path', "$gitFolder\bin;$pwshFolder;$path", 'Machine')

    if ($BuildTools) {
        Install $BuildTools @(
            '--quiet', '--wait', '--norestart', '--nocache', '--add', 'Microsoft.VisualStudio.Workload.VCTools',
            '--add', 'Microsoft.VisualStudio.Component.VC.Tools.ARM64', '--add', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
            '--add', 'Microsoft.VisualStudio.Component.Windows11SDK.26100'
        )
    }

    # Copies share a network, and every one has the same password. So nobody signs in over it.
    if (Get-Service -Name sshd -ErrorAction SilentlyContinue) {
        Stop-Service -Name sshd
        Set-Service -Name sshd -StartupType Disabled
    }
    # The rules for sharing files and printers, by a name that is the same in every language.
    Disable-NetFirewallRule -Group '@FirewallAPI.dll,-28502'
}

try {
    Install-Image
} catch {
    # SwiftVM shows this.
    [Console]::Error.WriteLine("$_")
    exit 1
}
