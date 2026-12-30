# === CONFIG ===
$ErrorActionPreference = "Continue"
$HoursBack    = 48
$CorpPrefixes = @("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16") # Замініть на реальні корпоративні CIDR
$since        = (Get-Date).AddHours(-$HoursBack)

function Out-Block([string]$Title, [scriptblock]$Body) {
    Write-Output "=== $Title ==="
    try {
        $res = & $Body
        if ($null -ne $res -and @($res).Count -gt 0) {
            Write-Output ($res | Format-Table -AutoSize | Out-String -Width 4096).TrimEnd()
        } else {
            Write-Output "<empty>"
        }
    } catch {
        Write-Output "[ERR] $($_.Exception.Message)"
    }
    Write-Output ""
}

function Convert-Ipv4ToUint32([string]$Ip) {
    $bytes = ([System.Net.IPAddress]$Ip).GetAddressBytes()
    [Array]::Reverse($bytes)
    [BitConverter]::ToUInt32($bytes, 0)
}

function Test-IpInCidr([string]$Ip, [string[]]$Cidrs) {
    if ([string]::IsNullOrWhiteSpace($Ip) -or -not $Cidrs) { return $false }
    $addr = $null
    if (-not [System.Net.IPAddress]::TryParse($Ip, [ref]$addr)) { return $false }
    if ($addr.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { return $false }

    $ipInt = Convert-Ipv4ToUint32 $addr.ToString()
    foreach ($cidr in $Cidrs) {
        if ([string]::IsNullOrWhiteSpace($cidr) -or ($cidr -notmatch '/')) { continue }
        $parts = $cidr.Split('/', 2)
        $netAddr = $null
        $maskBits = 0
        if (-not [System.Net.IPAddress]::TryParse($parts[0], [ref]$netAddr)) { continue }
        if (-not [int]::TryParse($parts[1], [ref]$maskBits)) { continue }
        if ($netAddr.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }

        $netInt = Convert-Ipv4ToUint32 $netAddr.ToString()
        $mask = if ($maskBits -eq 0) { [uint32]0 } else { ([uint32]::MaxValue -shl (32 - $maskBits)) }
        if (($ipInt -band $mask) -eq ($netInt -band $mask)) { return $true }
    }
    return $false
}

Write-Output "=== HOST: $env:COMPUTERNAME | TIME: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | USER: $env:USERNAME ==="
Write-Output ""

Out-Block "ADAPTERS (incl. hidden)" {
    Get-NetAdapter -IncludeHidden | Select-Object Name, Status, MacAddress, LinkSpeed, InterfaceDescription
}

Out-Block "ROUTES 0.0.0.0/0" {
    Get-NetRoute -DestinationPrefix "0.0.0.0/0" | Select-Object InterfaceAlias, NextHop, RouteMetric
}

Out-Block "GATEWAYS & IP" {
    Get-NetIPConfiguration | Select-Object InterfaceAlias, InterfaceIndex,
        @{N="IPv4";E={($_.IPv4Address.IPAddress -join ",")}},
        @{N="GW";E={($_.IPv4DefaultGateway.NextHop -join ",")}}
}

Out-Block "DNS SERVERS" {
    Get-DnsClientServerAddress | Where-Object { $_.ServerAddresses.Count -gt 0 } |
        Select-Object InterfaceAlias, AddressFamily, @{N="DNS";E={($_.ServerAddresses -join ",")}}
}

Out-Block "USB / MODEM / WIFI / BT DEVICES" {
    Get-PnpDevice -Class Net,USB,Modem | Where-Object {
        $_.FriendlyName -match 'RNDIS|NCM|CDC|Modem|Tether|Hotspot|Android|iPhone|WWAN|USB|Bluetooth|Wi-Fi|Wireless'
    } | Select-Object Class, Status, FriendlyName
}

Out-Block "VPN SERVICES" {
    Get-Service | Where-Object {
        $_.Name -match 'WireGuard|OpenVPN|ovpn|AnyConnect|vpnagent|Forti|Tailscale|ZeroTier|RasMan|IKEEXT|SstpSvc|Nord|Surfshark|ExpressVPN|ProtonVPN|WARP|Cloudflare' -or
        $_.DisplayName -match 'WireGuard|OpenVPN|AnyConnect|Forti|Tailscale|ZeroTier|Routing and Remote Access|IKE and AuthIP|VPN|WARP'
    } | Select-Object Name, Status, StartType
}

Out-Block "VPN PORTS (no svchost noise)" {
    $vpnProcRegex = 'wireguard|openvpn|vpnagent|forti|tailscale|zerotier|warp|cloudflared|anyconnect|strongswan|ipsec'
    $udp = Get-NetUDPEndpoint | ForEach-Object {
        $p = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
        [PSCustomObject]@{ Proto="UDP"; Local="$($_.LocalAddress):$($_.LocalPort)"; State="-"; PID=$_.OwningProcess; Process=$p.ProcessName }
    } | Where-Object { $_.Process -match $vpnProcRegex -or $_.Local -match ':(500|1194|1701|4500|51820)$' }

    $tcp = Get-NetTCPConnection | Where-Object { $_.State -in @("Listen","Established") } | ForEach-Object {
        $p = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
        [PSCustomObject]@{ Proto="TCP"; Local="$($_.LocalAddress):$($_.LocalPort)"; State=$_.State; PID=$_.OwningProcess; Process=$p.ProcessName }
    } | Where-Object { $_.Process -match $vpnProcRegex }

    @($udp + $tcp) | Sort-Object Proto, Process, Local | Select-Object -First 50
}

Out-Block "OFF-VPN CORP TCP CONNECTIONS" {
    $vpnIfIndexes = @(
        Get-NetAdapter -IncludeHidden | Where-Object {
            $_.InterfaceDescription -match 'VPN|TAP|TUN|WireGuard|Wintun|RAS|PPP|IPsec|AnyConnect|Forti|OpenVPN|Tailscale|WARP' -or
            $_.Name -match 'VPN|WG|TAP|TUN|Tailscale|WARP'
        } | Select-Object -ExpandProperty ifIndex
    )
    $ifMap = @{}
    Get-NetIPInterface -AddressFamily IPv4 | ForEach-Object { $ifMap[[int]$_.InterfaceIndex] = $_.InterfaceAlias }

    Get-NetTCPConnection -State Established | Where-Object {
        Test-IpInCidr $_.RemoteAddress $CorpPrefixes
    } | ForEach-Object {
        $idx = if ($null -ne $_.OwningInterfaceIndex) { [int]$_.OwningInterfaceIndex } else { -1 }
        $isVpn = ($idx -in $vpnIfIndexes)
        $ifName = if ($ifMap.ContainsKey($idx)) { $ifMap[$idx] } else { "N/A" }
        $p = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
        [PSCustomObject]@{
            Status    = if ($isVpn) { "VIA_VPN" } else { "OFF_VPN!" }
            Local     = "$($_.LocalAddress):$($_.LocalPort)"
            Remote    = "$($_.RemoteAddress):$($_.RemotePort)"
            Interface = $ifName
            Process   = $p.ProcessName
        }
    } | Sort-Object Status, Remote
}

Out-Block "NETWORK & PNP EVENTS (last $HoursBack h)" {
    foreach ($log in @(
        "Microsoft-Windows-NetworkProfile/Operational",
        "Microsoft-Windows-WLAN-AutoConfig/Operational",
        "Microsoft-Windows-Kernel-PnP/Configuration"
    )) {
        Get-WinEvent -FilterHashtable @{ LogName=$log; StartTime=$since } -MaxEvents 10 -ErrorAction SilentlyContinue |
            ForEach-Object {
                $msg = ($_.Message -replace '\s+',' ').Trim()
                if ($msg.Length -gt 120) { $msg = $msg.Substring(0, 120) }
                [PSCustomObject]@{
                    Time = $_.TimeCreated.ToString("yyyy-MM-dd HH:mm:ss")
                    Id   = $_.Id
                    Log  = ($log -split '/')[0] -replace 'Microsoft-Windows-',''
                    Msg  = $msg
                }
            }
    }
}