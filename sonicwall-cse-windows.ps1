# Run as administrator

################################################################################
# SonicWall Cloud Secure Edge Zero Touch Installation
# Confirm or update the following variables prior to running the script

# Deployment Information
# Obtain from the SonicWall Cloud Secure Edge admin console: Settings > App Deployment
$INVITE_CODE = $args[0]
$DEPLOYMENT_KEY = $args[1]
$APP_VERSION = $args[2]

# Device Registration and SonicWall Cloud Secure Edge App Configuration
# Check docs for more options and details:
# https://docs.banyansecurity.io/docs/feature-guides/manage-users-and-devices/device-managers/distribute-desktopapp/#mdm-config-json
$DEVICE_OWNERSHIP = "S"
$CA_CERTS_PREINSTALLED = $false
$SKIP_CERT_SUPPRESSION = $false
$IS_MANAGED_DEVICE = $false
$DEVICE_MANAGER_NAME = ""
$HIDE_SERVICES = $false
$DISABLE_QUIT = $false
$START_AT_BOOT = $true
$AUTO_LOGIN = $false
$HIDE_ON_START = $true
$DISABLE_AUTO_UPDATE = $false
$ALLOW_MULTIORG = $false
$ST_OVER_443 = $false

# User Information for Device Certificate
$MULTI_USER = $true

# Preview Feature: Allow App via NetFirewallRule for Windows Firewall.
$ALLOW_APP = $false


################################################################################


$currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (! $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Error "This script must be with admin privilege"
    exit 1
}

if (!$INVITE_CODE -or !$DEPLOYMENT_KEY) {
    Write-Host "Usage: "
    Write-Host "$PSCommandPath <INVITE_CODE> <DEPLOYMENT_KEY> <APP_VERSION (optional>"
    exit 1
}

# Wrap app version check in try block to capture response anyways when request
# is returned with status_code 302 (Moved Temporarily), causing the req to fail
if (!$APP_VERSION) {
    Write-Host "Checking for latest version of app"
    try {
        # Attempt the request; -MaximumRedirection 0 forces it to "fail" on the redirect
        $resp = Invoke-WebRequest -Uri "https://www.banyanops.com/app/windows/v3/latest" -MaximumRedirection 0 -ErrorAction SilentlyContinue -UseBasicParsing
    }
    catch {
        # Capture the response from the exception even though it "failed"
        $resp = $_.Exception.Response
    }

    if ($resp) {
        $loc = $resp.Headers.Location
        if ($loc -match 'sonicwallcse-([0-9]+\.[0-9]+\.[0-9]+)(-x64)?\.exe') {
            $APP_VERSION = $matches[1].Trim()
        }
    }
}

Write-Host "Installing with invite code: $INVITE_CODE"
Write-Host "Installing using deploy key: *****"
Write-Host "Installing app version: $APP_VERSION"

$logged_on_user = Get-WMIObject -class Win32_ComputerSystem | Select-Object -expand UserName
Write-Host "Installing app for user: $logged_on_user"

$global_profile_dir = "C:\ProgramData"




$MY_USER = ""
$MY_EMAIL = ""
function get_user_email() {
    if (!$MULTI_USER) {
        # for a single user device, assumes you can get user and email because device is joined to an
        # Azure AD domain: https://nerdymishka.com/articles/azure-ad-domain-join-registry-keys/
        # (you may use other techniques here as well)
        $intune_info = "HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo"
        if (Test-Path $intune_info) {
            Write-Host "Extracting user email from: $intune_info"
            $ADJoinInfo = Get-ChildItem -path $intune_info
            $ADJoinInfo = $ADJoinInfo -replace "HKEY_LOCAL_MACHINE","HKLM:"
            $ADJoinUser = Get-ItemProperty -Path $ADJoinInfo
            $script:MY_EMAIL = $ADJoinUser.UserEmail
            $script:MY_USER = $MY_EMAIL.Split("@")[0]
        }
    }
    Write-Host "Installing for user with name: $MY_USER"
    Write-Host "Installing for user with email: $MY_EMAIL"
    if (!$MY_EMAIL) {
        Write-Host "No user specified - device certificate will be issued to the default **STAGED USER**"
    }
}


function create_config() {
    Write-Host "Creating mdm-config json file"

    $sonicwall_cse_dir_name = "sonicwallcse"
    $global_config_dir = $global_profile_dir + "\" + $sonicwall_cse_dir_name
    $global_config_file = $global_config_dir + "\" + "mdm-config.json"

    $json = [pscustomobject]@{
        mdm_invite_code = $INVITE_CODE
        mdm_deploy_user = $MY_USER
        mdm_deploy_email = $MY_EMAIL
        mdm_device_ownership = $DEVICE_OWNERSHIP
        mdm_ca_certs_preinstalled = $CA_CERTS_PREINSTALLED
        mdm_skip_cert_suppression = $SKIP_CERT_SUPPRESSION
        mdm_present = $IS_MANAGED_DEVICE
        mdm_vendor_name = $DEVICE_MANAGER_NAME
        mdm_hide_services = $HIDE_SERVICES
        mdm_disable_quit = $DISABLE_QUIT
        mdm_start_at_boot = $START_AT_BOOT
        mdm_auto_login = $AUTO_LOGIN
        mdm_hide_on_start = $HIDE_ON_START
        mdm_disable_auto_update = $DISABLE_AUTO_UPDATE
        mdm_multi_org = $ALLOW_MULTIORG
        mdm_st_over_443 = $ST_OVER_443
    } | ConvertTo-Json

    New-Item -Path $global_profile_dir -Name $sonicwall_cse_dir_name -ItemType "directory" -Force | Out-Null
    Set-Content -Path $global_config_file -Value $json -NoNewLine
}


function download_install() {
    Write-Host "Downloading installer EXE"

    $tmp_dir_name = "sonicwallcsetemp"
    $tmp_dir = $global_profile_dir + "\" + $tmp_dir_name

    New-Item -Path $global_profile_dir -Name $tmp_dir_name -ItemType "directory" -Force | Out-Null

    $dl_file = $tmp_dir + "\" + "sonicwallcse-$APP_VERSION.exe"

    $progressPreference = 'silentlyContinue'
    $suffix = if ([version]$APP_VERSION -ge [version]"4.8.0") { "-x64" } else { "" }
    Invoke-Webrequest "https://www.banyanops.com/app/releases/sonicwallcse-$APP_VERSION$suffix.exe" -outfile $dl_file -UseBasicParsing
    $progressPreference = 'Continue'

    Write-Host "Run installer"
    Start-Process -FilePath $dl_file -ArgumentList "/S" -Wait
    Start-Sleep -Seconds 3
}


function stage() {
    Write-Host "Running staged deployment"

    if (Test-Path 'C:\Program Files\SonicWall Cloud Secure Edge\resources\bin\sonicwall-cse-admin-worker.exe') {
        $ADMIN_SERVER = "sonicwall-cse-admin-worker.exe"
    } else {
        $ADMIN_SERVER = "sonicwall-cse-admin.exe"
    }

    $process = Start-Process -FilePath "C:\Program Files\SonicWall Cloud Secure Edge\resources\bin\$ADMIN_SERVER" -ArgumentList "stage --key=$DEPLOYMENT_KEY" -Wait -PassThru
    if ($process.ExitCode -ne 0) {
        Write-Host "Error during staged deployment"
        exit 1
    }
    Start-Sleep -Seconds 3
    Write-Host "Staged deployment done. Have the logged_on_user start the SonicWall Cloud Secure Edge app to complete registration."
}


function create_scheduled_task($task_name) {
    Write-Host "Creating ScheduledTask $task_name for logged_on_user, so app launches upon next user login"
    $action = New-ScheduledTaskAction -Execute "C:\Program Files\SonicWall Cloud Secure Edge\SonicWall Cloud Secure Edge.exe"
    $trigger = New-ScheduledTaskTrigger -AtLogOn
    $principal = New-ScheduledTaskPrincipal -UserId $logged_on_user
    $task = New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal
    Register-ScheduledTask $task_name -InputObject $task
}

function delete_scheduled_task($task_name) {
    Write-Host "Deleting ScheduledTask $task_name"
    Unregister-ScheduledTask -TaskName $task_name -Confirm:$false
}

# since Windows doesn't have "su - username", we use scheduled_task to launch SonicWall Cloud Secure Edge app as logged_on user
function start_app() {
    Write-Host "Running ScheduledTask to start the SonicWall Cloud Secure Edge app as: $logged_on_user"
    $task_name = "StartSonicWallCSETemp"
    create_scheduled_task($task_name)
    Start-ScheduledTask -TaskName $task_name
    Start-Sleep -Seconds 5
    delete_scheduled_task($task_name)
}


function stop_app() {
    Write-Host "Stopping SonicWall Cloud Secure Edge app"
    Get-Process -Name "SonicWall Cloud Secure Edge" -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 2
}

function allow_app() {
    if ($ALLOW_APP) {
        New-NetFirewallRule `
            -DisplayName "SonicWall-CSE-App" `
            -Program "C:\Program Files\SonicWall Cloud Secure Edge\SonicWall Cloud Secure Edge.exe" `
            -Direction Outbound `
            -Action Allow `
            -Profile Public,Private,Domain
        }
}

if (($INVITE_CODE -eq "upgrade") -and ($DEPLOYMENT_KEY -eq "upgrade")) {
    Write-Host "Running upgrade flow"
    stop_app
    download_install
    start_app
} else {
    Write-Host "Running zero-touch install flow"
    stop_app
    get_user_email
    create_config
    download_install
    stage
    create_config
    allow_app
    start_app
}
# SIG # Begin signature block
# MIIrQgYJKoZIhvcNAQcCoIIrMzCCKy8CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCLSjBBPUI1R230
# aleiLhcO/KzWCY66eeo3Lh5V1VzKcKCCEucwggXdMIIDxaADAgECAgh7LJvTFoAy
# mTANBgkqhkiG9w0BAQsFADB8MQswCQYDVQQGEwJVUzEOMAwGA1UECAwFVGV4YXMx
# EDAOBgNVBAcMB0hvdXN0b24xGDAWBgNVBAoMD1NTTCBDb3Jwb3JhdGlvbjExMC8G
# A1UEAwwoU1NMLmNvbSBSb290IENlcnRpZmljYXRpb24gQXV0aG9yaXR5IFJTQTAe
# Fw0xNjAyMTIxNzM5MzlaFw00MTAyMTIxNzM5MzlaMHwxCzAJBgNVBAYTAlVTMQ4w
# DAYDVQQIDAVUZXhhczEQMA4GA1UEBwwHSG91c3RvbjEYMBYGA1UECgwPU1NMIENv
# cnBvcmF0aW9uMTEwLwYDVQQDDChTU0wuY29tIFJvb3QgQ2VydGlmaWNhdGlvbiBB
# dXRob3JpdHkgUlNBMIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEA+Q/d
# oyt9y9Aq/uxnhabnLhu6d+Hj9a+k7PpKXZHEV0drGHdrdvL9k+Q9D8IWngtmw1aU
# nheDhc5W7/IW/QBi9SIJVOhlF05BueBPRpeqG8i4bmJeabFf2yoCfvxsyvNB2O3Q
# 6Pw/YUjtsAMUHRAOSxngu07shmX/NvNeZwILnYZVYf16OO3+4hkAt2+hUGJ1dDyg
# +sglkrRueiLH+B6h47LdkTGrKx0E/6VKBDfphaQzK/3i1lU0fBmkSmjHsqjTt8qh
# k4jrwZe8jPkd2SKEJHTHBD1qqSmTzOu4W+H+XyWqNFjIwSNUnRuYEcM4nH49hmyl
# D0CGfAL0XAJPKMuucZ8POsgz/hElNer8usVgPdl8GNWyqdN1eANyIso6wx/vLOUu
# qfqeLLZRRv2vA9bqYGjqhRY2a4XpHsCz3cQk3IAqgUFtlD7I4MmBQQCeXr9/xQiY
# ohgsQkCz+W84J0tOgPQ9gUfgiHzqHM61dVxRLhwrfxpyKOcAtdF0xtfkn60Hk7ZT
# NTX8N+TD9l0WviFz3pIK+KBjaryWkmo++LxlVZve9Q2JJgT8JRqmJWnLwm3KfOJZ
# X5es6+8uyLzXG1k8K8zyGciTaydjGc/86Sb4ynGbf5P+NGeETpnr/LN4CTNwumam
# du0bc+sapQ3EIhMglFYKTixsTrH9z5wJuqIz7YcCAwEAAaNjMGEwHQYDVR0OBBYE
# FN0ECQei9Xp9UlMSkpXuOIAlDaZZMA8GA1UdEwEB/wQFMAMBAf8wHwYDVR0jBBgw
# FoAU3QQJB6L1en1SUxKSle44gCUNplkwDgYDVR0PAQH/BAQDAgGGMA0GCSqGSIb3
# DQEBCwUAA4ICAQAgGBGUKfsmnRweHnBh8ZVyk3EkrWiTWI4yrxuzcAP8JSt0hZA9
# eGr0uYullzu1GJG7Hqf5QFuR+VWZrx4R0Fwdp2bjsZQHDDI5puobsHnYHZxwROOK
# 3cT5lR+KOEM/AYWlR6c9RrK85SJo93uc2Cw+CiHILTOsv8WBmTF0wXVxxb6x8CNF
# 9J1r/BljnaO8BMYYCyW7U4kPs4BQ3kXuRH+rlHhkmNP2KN2H2HBldPsOuRPrpw9h
# qTKWzN677WNMGLupQPegVG4giHF1GOp6tDRy4CMnd1y2kOqGJUCr7zMPy5+CvqIg
# +/a1LRrmwoWxdA/7yGUCpFIBR91JIsG/2OtrrH7e7GMzFbcjCI/GD41BWt2OxbmP
# 5UU/eNu60htAsf5xTT/ggaK6XrTsFeCT3QgffuFVmQsh3pOeCvvmo0m9NjD+53ey
# oHWXtS2BiBdlIPfakACfyVLMMso1fPU9D9gr1/UmbMkGNJYW6nBZGjJ5eQu2iH8P
# Ukg9v2zYokQu0U63cljTiROV/kSr+NeLG26cvCygW9VqAK9fN+HV+hALmJyG5yaP
# zvDsbopXC4DjTrLAoGNhkLpVaDd0araS25+hhiK2ZScO7LafQmDkZ8K12kELxNOL
# YRu8+h+RK9dEB166KazZxenvU0ha64DxKFghzbAGVfsnP1OQcKkEHlcnuTCCBnIw
# ggRaoAMCAQICCGQzUdPHOJ8IMA0GCSqGSIb3DQEBCwUAMHwxCzAJBgNVBAYTAlVT
# MQ4wDAYDVQQIDAVUZXhhczEQMA4GA1UEBwwHSG91c3RvbjEYMBYGA1UECgwPU1NM
# IENvcnBvcmF0aW9uMTEwLwYDVQQDDChTU0wuY29tIFJvb3QgQ2VydGlmaWNhdGlv
# biBBdXRob3JpdHkgUlNBMB4XDTE2MDYyNDIwNDQzMFoXDTMxMDYyNDIwNDQzMFow
# eDELMAkGA1UEBhMCVVMxDjAMBgNVBAgMBVRleGFzMRAwDgYDVQQHDAdIb3VzdG9u
# MREwDwYDVQQKDAhTU0wgQ29ycDE0MDIGA1UEAwwrU1NMLmNvbSBDb2RlIFNpZ25p
# bmcgSW50ZXJtZWRpYXRlIENBIFJTQSBSMTCCAiIwDQYJKoZIhvcNAQEBBQADggIP
# ADCCAgoCggIBAJ+DE3OqsMZtIcvbi3qHdNBx3I6Xcprku4g0tN2AA8YvRaR0mr8e
# D1Dqnm1485/6USapPZ3RspRXPvs5iRuRK1bvZ8vmC+MOOYzGNfSMPd0l6QGsF0J9
# WBZA3PnVKEQdlWQwYTpk8pfXc0x9eyMCbfN161U9b6otxK++dKxd/mq2/OpceekP
# Q5y1UgUP7z6xsY/QSa2m40IZVD/zLw6hy3z+E/kjOdolHLg+AEo6bzIwN2Qex651
# B9hV0hjJDoq8o1zwfAqnhYHCDq+PmVzTYCW8g1ppHCUTzXL165yAm9wsZ8TdyQmY
# 1XPrxCGj5TKOPi9SmMZgN2SMsm9KVHIYzCeH+s11omMhTLU9ZP0rpptVryZMYLS5
# XP6rQ72t0BNmUB8L0omm/9eABvHDEQIzM2EX91Yfji87aOcV8XdWSimeA9rCKyZh
# MlugVuVJKY02p/XHUqJWAyAvOHiAvfYGrkE0y5RFvZvHiRgfC7r/qa5qQJkT3e9Q
# 3wG68gTW0DHfNDheV1vIOB5W1KxIpu3/+bjBO+3CJL5EYKd3zdU9mFm0Q+qqYH3N
# wuUv8ev11CDVlzRuXQRrBRHS05KMCSdE7U81MUZ+dBkFYuyJ4+ojcJjk0S/UihMY
# RpNl5Vhz00w9J3oiP8P4o1W3+eaHguxFHsVuOnyxTrmraPebY9WRQbypAgMBAAGj
# gfswgfgwDwYDVR0TAQH/BAUwAwEB/zAfBgNVHSMEGDAWgBTdBAkHovV6fVJTEpKV
# 7jiAJQ2mWTAwBggrBgEFBQcBAQQkMCIwIAYIKwYBBQUHMAGGFGh0dHA6Ly9vY3Nw
# cy5zc2wuY29tMBEGA1UdIAQKMAgwBgYEVR0gADATBgNVHSUEDDAKBggrBgEFBQcD
# AzA7BgNVHR8ENDAyMDCgLqAshipodHRwOi8vY3Jscy5zc2wuY29tL3NzbC5jb20t
# cnNhLVJvb3RDQS5jcmwwHQYDVR0OBBYEFFTC/hCVAJPNavXnwNfZsku4jwzjMA4G
# A1UdDwEB/wQEAwIBhjANBgkqhkiG9w0BAQsFAAOCAgEA9Q8mh3CvmaLK9dbJ8I1m
# PTmC04gj2IK/j1SEJ7bTgwfXnieJTYSOVNEg7mBD21dCPMewlfa+zOqjPY5PBsYr
# WYZ/63MbyuVAJuA9b8z2vXHGzX0OIEA51gXSr5QIv3/CUbcrtXuDIfBj2uWc4Wku
# dR1Oy2Ee9aUz3wKdFdntaZNXukZFLoC8Zb7nEj7eR/+QnBCt9laypNT61vwuvJch
# s3aD0pH6BlDRsYAogP7brQ9n7fh93NlwW3q6aLWzSmYXj+fw51fdaf68XuHVjJ8T
# u5WaFft5K4XVbT5nR24bB1z7VEUPFhEuEcOwvLVuHDNXlB7+QjRGjjFQTtszV5X6
# OOTmEturWC5Ft9kiyvRaR0ksKOhPjEI8ZGjp5kOsGZGpxxOCX/xxCje3nVB7PF33
# olKCNeS159MKb2v+jfmk19UdS+d9Ygj42desmUnbtYRBFC72LmCXU0ua/vGIenS6
# nnXp4NqnycwsO3tMCnjPlPc2YLaDPIpUy04NaCqUEXUmFOogN8zreRd2VXhxbeJJ
# ODM32+RsWccjYua8zi5US/1eAyrI3R5LcUTQdT4xYmWLKabtJOF6HYQ0f6QXfLSs
# fT81WMvDvxrdn1RWbUXlU/OIiisxo8o+UNEANOwnCMNnxlzoaL/PLhZluDxm/zuy
# lauajZ3MlPDteFB/7GRHo50wggaMMIIEdKADAgECAhAh6vUmC8Q8FWUopUUBLE8v
# MA0GCSqGSIb3DQEBCwUAMHgxCzAJBgNVBAYTAlVTMQ4wDAYDVQQIDAVUZXhhczEQ
# MA4GA1UEBwwHSG91c3RvbjERMA8GA1UECgwIU1NMIENvcnAxNDAyBgNVBAMMK1NT
# TC5jb20gQ29kZSBTaWduaW5nIEludGVybWVkaWF0ZSBDQSBSU0EgUjEwHhcNMjYw
# ODExMTM0MjQyWhcNMjcwODEwMTM0MjQyWjBzMQswCQYDVQQGEwJVUzEQMA4GA1UE
# CAwHRmxvcmlkYTEaMBgGA1UEBwwRQWx0YW1vbnRlIFNwcmluZ3MxFDASBgNVBAoM
# C1Byb1ZhbCBUZWNoMSAwHgYDVQQDDBdQcm92YWwgVGVjaG5vbGdpZXMsIEluYzCC
# AaIwDQYJKoZIhvcNAQEBBQADggGPADCCAYoCggGBAOFny4xuSScGqNDS9J4Ng+4r
# Ue3bxtcdPHQAvHWXWtgezNUVSg021J8/ZaKM2SSpQJdmX8EpN4pOXNgxkpc1fyKT
# azKZFk0Ex1mWlvXUc2zZPvjVOxKEUC34JGHA4ngKxzSjtvvbgGMTNg5oegVpNZZy
# gbRYxVr8EVGIMwp8jQUW3KqfRLIA9fX3gRfC4trEiBQHATYtIJxOu2KV3f5SQ3GQ
# UoPbuf7hlJR19a/4X1NcUFfnbHaaIX27AMHRmw2Xpz5plFA03rbzQScAf679fJqN
# L6hb3/bruXl8ZbyccQYNIwPvVETrUanXRraH+ab3oxZUfvF7TpjI1IoIn3AuFonx
# pznA03Ml9eQhU4VIgxLtPe1UQxXh7Q9wv5/bo71RGqmo8Gx6ks0HV3JMPwm91dgo
# WYtZkvxuc151PQlZSi7bHVZM8XJyqtZq2xsFXmQJtzn+D0/OaZVW1+dhy8q1ZQ69
# py/8uSZZiHRg+WTaqvsnOJjQfgydnjgo7MFckmWXzwIDAQABo4IBlTCCAZEwDAYD
# VR0TAQH/BAIwADAfBgNVHSMEGDAWgBRUwv4QlQCTzWr158DX2bJLuI8M4zB6Bggr
# BgEFBQcBAQRuMGwwSAYIKwYBBQUHMAKGPGh0dHA6Ly9jZXJ0LnNzbC5jb20vU1NM
# Y29tLVN1YkNBLUNvZGVTaWduaW5nLVJTQS00MDk2LVIxLmNlcjAgBggrBgEFBQcw
# AYYUaHR0cDovL29jc3BzLnNzbC5jb20wUQYDVR0gBEowSDAIBgZngQwBBAEwPAYM
# KwYBBAGCqTABAwMBMCwwKgYIKwYBBQUHAgEWHmh0dHBzOi8vd3d3LnNzbC5jb20v
# cmVwb3NpdG9yeTATBgNVHSUEDDAKBggrBgEFBQcDAzBNBgNVHR8ERjBEMEKgQKA+
# hjxodHRwOi8vY3Jscy5zc2wuY29tL1NTTGNvbS1TdWJDQS1Db2RlU2lnbmluZy1S
# U0EtNDA5Ni1SMS5jcmwwHQYDVR0OBBYEFB2V1gGPcQjIf/gJtOW3SyAGpK9kMA4G
# A1UdDwEB/wQEAwIHgDANBgkqhkiG9w0BAQsFAAOCAgEAB163rlUknh/QVZh9wSHM
# X9cGN+H9yWmNbHypDzs8jfthh8OA6El/TUbwGSNb9iNxdDMMG3yMeIR+H20gcZUX
# yRHcaGMr1WeJjPz/goB1nJ2mu3NNjABiwJwSCnFwJHhcnTD9kQ6/P52WJGgXjtCG
# C3Ibgq2+YxnZPnQwDMRO5kbFnYCU3t18Ctr0xjkyqdRDLXjE63AF6IIpQh9aTRus
# 7kB9x4vVfEAkOWN1qEvP+Iwg3eOix0Hjan6ZWlyuB1yI5HJFvWG2UeES/rUnIrI9
# XtJ94lm81LzPmfBNEPB1eNBQtnMZIU1A0r2BE7UWI4NJoY0l4xaW6D/lhF6HU2v2
# fxSKxH4bKL00NbxskRb/S5TIJSmytg/tddsP5o/Cbi8uuLaZKfGPW2AXugR+avy6
# 5yYOsB1K20jdtNwqbuBOU2qfBtUBlb+NqC707AxUdBPR3iZkG8dgl616alk7tjnv
# O1e5NicyZg1h/4lyMgLcCy1rYPxlcjRJTyqtlPme3zbBPFJjUU7jTZClyo1OCLXE
# hkagn6xFQUHZT90wt8ckIzS6AmcUF1fdTdPTGp3tTQKO950uLd9B+uiIFjaQyPBd
# LPJtQ/loVE0MV/kZGDmmkVd7G9vOVNY665FM60wrrwRFD3xKWKgOkyWAKNPWZ3yx
# Jmb2YXppnrPnznRIeFwefR8xghexMIIXrQIBATCBjDB4MQswCQYDVQQGEwJVUzEO
# MAwGA1UECAwFVGV4YXMxEDAOBgNVBAcMB0hvdXN0b24xETAPBgNVBAoMCFNTTCBD
# b3JwMTQwMgYDVQQDDCtTU0wuY29tIENvZGUgU2lnbmluZyBJbnRlcm1lZGlhdGUg
# Q0EgUlNBIFIxAhAh6vUmC8Q8FWUopUUBLE8vMA0GCWCGSAFlAwQCAQUAoIGvMBQG
# CisGAQQBgjcCAQwxBjAEoQKAADAZBgkqhkiG9w0BCQMxDAYKKwYBBAGCNwIBBDAc
# BgorBgEEAYI3AgELMQ4wDAYKKwYBBAGCNwIBFTAtBgkqhkiG9w0BCTQxIDAeMA0G
# CWCGSAFlAwQCAQUAoQ0GCSqGSIb3DQEBCwUAMC8GCSqGSIb3DQEJBDEiBCAF2dJP
# F5yY+Hr/J8UzGHuvMFkgCV0ooS2HFdrJ+5pQRTANBgkqhkiG9w0BAQsFAASCAYAY
# +xvQThSG/iRaAIW78Sr3LSo0o964HpxQAiC+gdTI2ylP0AZ2I1JZTgG8UnJ4xuEL
# nXLZZrbWQ3z5jjB/Dks7h9e2l6mu4ezIlr+6c8uIBKtUVZHZLOqk8OMcygzcLdrI
# 8bWx7Km2ajliupf69BYZGsyIouK9jtkYDFlmHAmH3sNcnQCg86iuCC0SPD43n0jH
# iTDu0vK4ZM2Y99RXtYHkN14TzcSOZyAab6pZ8FEw05tzZZrpGZOSqeUJoqtvpClY
# QtusqW7uVRwLNcaHDjyXUvxB09c2OvZMG7gQmFzEscpDNyk8fiHemZI6zw6JCMy5
# wpaSVwwqOjKlXr7ZuuDLY62IFiTTDTBO3naDmB5bRPEECJo9oO/g64ZylIPCZk+h
# lysTi/wV7yt0NStzFDQO7Z6AEZdDldL1GNHsDBVYfrnHuN7N6X6qom6fh938Ro3Y
# pJsOO1enbyInW+oknTszb1vn/5oBS/QS+GhDR8Ocuxid8t1/6FaimFX8GPP9Tb+h
# ghTDMIIUvwYKKwYBBAGCNwMDATGCFK8wghSrBgkqhkiG9w0BBwKgghScMIIUmAIB
# AzENMAsGCWCGSAFlAwQCATB/BgsqhkiG9w0BCRABBKBwBG4wbAIBAQYMKwYBBAGC
# qTABAwYBMDEwDQYJYIZIAWUDBAIBBQAEICGAXLBr4ksOWM4U8TlVlFYLFpuk0c6P
# JMPIhaAZWwe3AghtHNYEjK1gGRgPMjAyNjEyMTcxNTA4MjFaMAMCAQECBgGihIwQ
# wKCCEacwggTzMIIC26ADAgECAhBUQ/g3vVruGAGEcrhc2o7jMA0GCSqGSIb3DQEB
# CwUAMHIxCzAJBgNVBAYTAlVTMQ4wDAYDVQQIDAVUZXhhczEQMA4GA1UEBwwHSG91
# c3RvbjERMA8GA1UECgwIU1NMIENvcnAxLjAsBgNVBAMMJVNTTC5jb20gVGltZXN0
# YW1waW5nIElzc3VpbmcgUlNBIENBIDIwHhcNMjYwNjEyMTcyMjQ2WhcNMzYwNjA5
# MTcyMjQ1WjBuMQswCQYDVQQGEwJVUzEOMAwGA1UECAwFVGV4YXMxEDAOBgNVBAcM
# B0hvdXN0b24xETAPBgNVBAoMCFNTTCBDb3JwMSowKAYDVQQDDCFTU0wuY29tIFRp
# bWVzdGFtcGluZyBVbml0IDIwMjYgRTEwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNC
# AAToJYu4ZhMuSJI48ws2yQ4G2FewiFFIDjp945DC9ItwNo2Hq/FTMEoTHUp0UFEW
# zs4eucf8rRUDoxsNAgWlSDQ9o4IBUjCCAU4wHwYDVR0jBBgwFoAUcJplwUOAo/zp
# sWSJbvEwnAkhyXwwTQYIKwYBBQUHAQEEQTA/MD0GCCsGAQUFBzAChjFodHRwOi8v
# Y2VydC5zc2wuY29tL1NTTC5jb20tdGltZVN0YW1waW5nLUktUjIuY2VyMFEGA1Ud
# IARKMEgwPAYMKwYBBAGCqTABAwYBMCwwKgYIKwYBBQUHAgEWHmh0dHBzOi8vd3d3
# LnNzbC5jb20vcmVwb3NpdG9yeTAIBgZngQwBBAIwFgYDVR0lAQH/BAwwCgYIKwYB
# BQUHAwgwQgYDVR0fBDswOTA3oDWgM4YxaHR0cDovL2NybHMuc3NsLmNvbS9TU0wu
# Y29tLXRpbWVTdGFtcGluZy1JLVIyLmNybDAdBgNVHQ4EFgQUJ6wDVrooaroXO4M9
# QH95qCTswzwwDgYDVR0PAQH/BAQDAgeAMA0GCSqGSIb3DQEBCwUAA4ICAQBPdm7O
# /AOewhlNcGf6GOa4FeDMHXZ9tjFP25h7pm+G+ltlYpzINCBpwROQ/DyTrJ6qdgJj
# IVnTreUw8SoCEAPacwbrXhmHs+0db0Nap+yCK/Fs9gF4363tTGCRhPd7GltYx08S
# oG1ZXIc68twq8zGAlZ8mMA3BWTBUN+TL+Ptx/bz6KKY3w8pztL+7z8t6dFGdXZbZ
# h+dxGeTP0J+zmdEPNpmC6IeuunYbHCCc1BIfgYGMc6Xc/MuydVsahkqLhkSOBe6m
# ziYYY4rv4YHYcCVCf45L3jhweqWQfSASW3ZZ7OgI1GkQumH2prG4GeNISpdZZ+AT
# rIYHA7S7Eo2qlZVMeYDCvpK8E+h/G5tci4Sf2K9HgIs64DFRKsnjVkGD+qobSgmM
# XoaREpvGrtzJZKQRlgmGYoKDYeDl9cdqA7GLBuafkk9nW+FYKtuTe/91PHaC9Mrn
# 56sLkf3+tNyWNQjvvrJ3at+GN+Sm/ICxu1ezgPueufDyL3Civn5921FIkFXGrMub
# KQV+2gvRSnZD763IoJR2uJt1yesHgcpLez63cCN1xsDToMIvwaJ9CL18vTJEFE2U
# DijoE/5KvvnkxoI2NRFhkO8PLEkcEFPtyqNkjCyJHyz7rzrSegVsEG12B7YjDsI8
# L/VDfUjbuFWiVLsHTJqje/xfYy1bLeaxmVdNwTCCBd0wggPFoAMCAQICCHssm9MW
# gDKZMA0GCSqGSIb3DQEBCwUAMHwxCzAJBgNVBAYTAlVTMQ4wDAYDVQQIDAVUZXhh
# czEQMA4GA1UEBwwHSG91c3RvbjEYMBYGA1UECgwPU1NMIENvcnBvcmF0aW9uMTEw
# LwYDVQQDDChTU0wuY29tIFJvb3QgQ2VydGlmaWNhdGlvbiBBdXRob3JpdHkgUlNB
# MB4XDTE2MDIxMjE3MzkzOVoXDTQxMDIxMjE3MzkzOVowfDELMAkGA1UEBhMCVVMx
# DjAMBgNVBAgMBVRleGFzMRAwDgYDVQQHDAdIb3VzdG9uMRgwFgYDVQQKDA9TU0wg
# Q29ycG9yYXRpb24xMTAvBgNVBAMMKFNTTC5jb20gUm9vdCBDZXJ0aWZpY2F0aW9u
# IEF1dGhvcml0eSBSU0EwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQD5
# D92jK33L0Cr+7GeFpucuG7p34eP1r6Ts+kpdkcRXR2sYd2t28v2T5D0PwhaeC2bD
# VpSeF4OFzlbv8hb9AGL1IglU6GUXTkG54E9Gl6obyLhuYl5psV/bKgJ+/GzK80HY
# 7dDo/D9hSO2wAxQdEA5LGeC7TuyGZf82815nAgudhlVh/Xo47f7iGQC3b6FQYnV0
# PKD6yCWStG56Isf4HqHjst2RMasrHQT/pUoEN+mFpDMr/eLWVTR8GaRKaMeyqNO3
# yqGTiOvBl7yM+R3ZIoQkdMcEPWqpKZPM67hb4f5fJao0WMjBI1SdG5gRwzicfj2G
# bKUPQIZ8AvRcAk8oy65xnw86yDP+ESU16vy6xWA92XwY1bKp03V4A3IiyjrDH+8s
# 5S6p+p4stlFG/a8D1upgaOqFFjZrhekewLPdxCTcgCqBQW2UPsjgyYFBAJ5ev3/F
# CJiiGCxCQLP5bzgnS06A9D2BR+CIfOoczrV1XFEuHCt/GnIo5wC10XTG1+SfrQeT
# tlM1Nfw35MP2XRa+IXPekgr4oGNqvJaSaj74vGVVm971DYkmBPwlGqYlacvCbcp8
# 4llfl6zr7y7IvNcbWTwrzPIZyJNrJ2MZz/zpJvjKcZt/k/40Z4ROmev8s3gJM3C6
# ZqZ27Rtz6xqlDcQiEyCUVgpOLGxOsf3PnAm6ojPthwIDAQABo2MwYTAdBgNVHQ4E
# FgQU3QQJB6L1en1SUxKSle44gCUNplkwDwYDVR0TAQH/BAUwAwEB/zAfBgNVHSME
# GDAWgBTdBAkHovV6fVJTEpKV7jiAJQ2mWTAOBgNVHQ8BAf8EBAMCAYYwDQYJKoZI
# hvcNAQELBQADggIBACAYEZQp+yadHB4ecGHxlXKTcSStaJNYjjKvG7NwA/wlK3SF
# kD14avS5i6WXO7UYkbsep/lAW5H5VZmvHhHQXB2nZuOxlAcMMjmm6huwedgdnHBE
# 44rdxPmVH4o4Qz8BhaVHpz1GsrzlImj3e5zYLD4KIcgtM6y/xYGZMXTBdXHFvrHw
# I0X0nWv8GWOdo7wExhgLJbtTiQ+zgFDeRe5Ef6uUeGSY0/Yo3YfYcGV0+w65E+un
# D2GpMpbM3rvtY0wYu6lA96BUbiCIcXUY6nq0NHLgIyd3XLaQ6oYlQKvvMw/Ln4K+
# oiD79rUtGubChbF0D/vIZQKkUgFH3Ukiwb/Y62usft7sYzMVtyMIj8YPjUFa3Y7F
# uY/lRT9427rSG0Cx/nFNP+CBorpetOwV4JPdCB9+4VWZCyHek54K++ajSb02MP7n
# d7KgdZe1LYGIF2Ug99qQAJ/JUswyyjV89T0P2CvX9SZsyQY0lhbqcFkaMnl5C7aI
# fw9SSD2/bNiiRC7RTrdyWNOJE5X+RKv414sbbpy8LKBb1WoAr1834dX6EAuYnIbn
# Jo/O8OxuilcLgONOssCgY2GQulVoN3RqtpLbn6GGIrZlJw7stp9CYORnwrXaQQvE
# 04thG7z6H5Er10QHXroprNnF6e9TSFrrgPEoWCHNsAZV+yc/U5BwqQQeVye5MIIG
# yzCCBLOgAwIBAgIQUp27wriJh/WDgOCw66IGNjANBgkqhkiG9w0BAQsFADB8MQsw
# CQYDVQQGEwJVUzEOMAwGA1UECAwFVGV4YXMxEDAOBgNVBAcMB0hvdXN0b24xGDAW
# BgNVBAoMD1NTTCBDb3Jwb3JhdGlvbjExMC8GA1UEAwwoU1NMLmNvbSBSb290IENl
# cnRpZmljYXRpb24gQXV0aG9yaXR5IFJTQTAeFw0yNjA2MTIxNjQyMTVaFw00MTAy
# MTIxNzM5MzlaMHIxCzAJBgNVBAYTAlVTMQ4wDAYDVQQIDAVUZXhhczEQMA4GA1UE
# BwwHSG91c3RvbjERMA8GA1UECgwIU1NMIENvcnAxLjAsBgNVBAMMJVNTTC5jb20g
# VGltZXN0YW1waW5nIElzc3VpbmcgUlNBIENBIDIwggIiMA0GCSqGSIb3DQEBAQUA
# A4ICDwAwggIKAoICAQCfL6vmc02QvDFGmzYHeVpQY1T3Lu9aInnTXfJ/SJfPrltB
# 3Br1uOPyX9KR5eocap9KHYWhp77zQTyYMR/3egjCOzLYJfZxeYrGq0XwckZgHh/r
# JGEoQPnTCRs7KwvTYhd/78RmdrjiN9+GFXPg5T+TnbFD8+ciD+4WFzZaT5Jz8Ieo
# Cv6VhWQ/PsvLlGoH1/VEoav0kLftbUuBV0cLnR00h2xrdBc+GW1hm5tHeekTgFt+
# LSOhRbmfk7RrLB43jlH9hUvEDRgaWnU4dV9WeyperxuGfDUtziSMnpc6BeU6XD9r
# zN7ntO9t25mXd6F7BOa87QCTL+eo5YNL0g8/F3F0bq+msFtK4eXE0A0EBsdOIWCR
# 9mZ/R1liVP8CdkigXECrQcgs+iV/g6BaARPvpKJZKWbZdhEhfBWOl6obSmW9fBEh
# AHNKIQmPtB5AWcK8fHiBAwg283f7Ib/WvGERtqMa97S1M/eVfg884dUATRAmnhnM
# 8jVhgmSFVGuJVXFVFTgWyDgE/A/oj5guYdvW1nhEvA4U0uH+AlgOA+UKEKjE6iAX
# FeDA9lmsPIRFgHRp457FbQ4ppw3hFG71yoXYoq78BvkAvt5gMtUZQ+sQTJhsgwCl
# Uqql5tzT+MNCeIL7euRq5ECOBVzybWKn8JCAbUPDhn26VVEBj1VHplrbouxNtQID
# AQABo4IBUTCCAU0wEgYDVR0TAQH/BAgwBgEB/wIBADAfBgNVHSMEGDAWgBTdBAkH
# ovV6fVJTEpKV7jiAJQ2mWTBNBggrBgEFBQcBAQRBMD8wPQYIKwYBBQUHMAKGMWh0
# dHA6Ly9jZXJ0LnNzbC5jb20vU1NMY29tLVJvb3RDQS1SU0EtNDA5Ni1SMS5jZXIw
# PwYDVR0gBDgwNjA0BgRVHSAAMCwwKgYIKwYBBQUHAgEWHmh0dHBzOi8vd3d3LnNz
# bC5jb20vcmVwb3NpdG9yeTATBgNVHSUEDDAKBggrBgEFBQcDCDBCBgNVHR8EOzA5
# MDegNaAzhjFodHRwOi8vY3Jscy5zc2wuY29tL1NTTGNvbS1Sb290Q0EtUlNBLTQw
# OTYtUjEuY3JsMB0GA1UdDgQWBBRwmmXBQ4Cj/OmxZIlu8TCcCSHJfDAOBgNVHQ8B
# Af8EBAMCAYYwDQYJKoZIhvcNAQELBQADggIBAGUUW80x6YDqIGIFijnogpCNaFa5
# Bpgq6jiql/Qok0REC3WDP4ewDZIvfED9X4QDxJE80/1K9fSKz7mYOymli+krJgap
# g/fpgVbSZsXUXRm1fG6YJRQ79lXmYE0oN/lDg9jtBvR5YB6lRzSs0mv8y+flmJd8
# k/ENvbGZyDxpEPrnb+ev46uTZQE/QTjeIl0jgsXtWzb1HdIZEthk7EzXkMjhB5uw
# pGXQoOV/g6ZgYIpzu6ZPGJuRm03ULUpaCd/2Np1T8nCfJJpgQGDHr+/4VULpIY43
# OJjtNy8j0xX6pjEdQ+U6boBpA/Z1LhuNZeebzqV0JtSTG04AK6ZJ9P3vTvsk2JVr
# s9nUgGR3/Y8TUALyCztT79iTUE31dE8iLXmT+4DXEX2h557koaPKIYqSohPtbxCS
# BRPnN4KKcUqRwpp9kxxE5JVile2a1CoYZHaDi49ionQrWGazqAlese3/finwz0+t
# Xyg1Z7RmXUSsMy1ed1SDeqEkvikDdlSWjvDmUzmaX4DuKOv/caTa/hBGgN4TZKGZ
# Nd0eC2qjwv99PXX2ZhwRPJwTY1gZFewGXc3SvMOwdGvw/dOumuqFGtfTiJLQ/t5D
# 6UPGBLfKEafc7NYaEO30Z/bHWp7T+p2EUBU6RfHMxnPhRq3rGwB/NfT7+bwYQpbk
# 6PD8dj6Qu9XDNI87MYICVjCCAlICAQEwgYYwcjELMAkGA1UEBhMCVVMxDjAMBgNV
# BAgMBVRleGFzMRAwDgYDVQQHDAdIb3VzdG9uMREwDwYDVQQKDAhTU0wgQ29ycDEu
# MCwGA1UEAwwlU1NMLmNvbSBUaW1lc3RhbXBpbmcgSXNzdWluZyBSU0EgQ0EgMgIQ
# VEP4N71a7hgBhHK4XNqO4zALBglghkgBZQMEAgGgggFgMBoGCSqGSIb3DQEJAzEN
# BgsqhkiG9w0BCRABBDAcBgkqhkiG9w0BCQUxDxcNMjYxMjE3MTUwODIxWjAoBgkq
# hkiG9w0BCTQxGzAZMAsGCWCGSAFlAwQCAaEKBggqhkjOPQQDAjAvBgkqhkiG9w0B
# CQQxIgQguynOsaMirvc0ucN7LUIR+DRti5Zzwoh/F6nqppxHaswwgcgGCyqGSIb3
# DQEJEAIvMYG4MIG1MIGyMIGvBCBXT+oXqvpefGormwjJmLFzXkULOHPKROaiTKCT
# DmPzsDCBijB2pHQwcjELMAkGA1UEBhMCVVMxDjAMBgNVBAgMBVRleGFzMRAwDgYD
# VQQHDAdIb3VzdG9uMREwDwYDVQQKDAhTU0wgQ29ycDEuMCwGA1UEAwwlU1NMLmNv
# bSBUaW1lc3RhbXBpbmcgSXNzdWluZyBSU0EgQ0EgMgIQVEP4N71a7hgBhHK4XNqO
# 4zAKBggqhkjOPQQDAgRHMEUCIAUzvTmMp0p8tfrENMGVlHQHuWh7o4E4DRN6hjOk
# qnpXAiEAi4VNwHnRIXIGnappLLIWDuHkZVUTsuPTs6qEvpfNHv4=
# SIG # End signature block
