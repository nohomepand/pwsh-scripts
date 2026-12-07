<#
.SYNOPSIS
    インタラクティブ・シリアルシェル・スクリプト
.DESCRIPTION
    指定されたCOMポートとボーレートでシリアル通信を行い、キーボード入力を即時送信します。
.PARAMETER PortName
    接続するCOMポート名（デフォルト: COM9）
.PARAMETER BaudRate
    通信速度（デフォルト: 115200）
.PARAMETER MaxAttempts
    接続試行の最大回数（デフォルト: 10）
.PARAMETER RetryIntervalSec
    接続失敗時の再試行間隔（秒）（デフォルト: 2）
.PARAMETER LocalEcho
    ローカルエコーを有効化します（未指定時は無効）
.EXAMPLE
    .\ps-serial.ps1
.EXAMPLE
    .\ps-serial.ps1 -PortName "COM3" -BaudRate 9600
.EXAMPLE
    .\ps-serial.ps1 -LocalEcho
.EXAMPLE
    .\ps-serial.ps1 -h
#>
param (
    [string]$PortName = "COM9",
    [int]$BaudRate = 115200,
    [int]$MaxAttempts = 10,
    [int]$RetryIntervalSec = 2,
    [switch]$LocalEcho,

    # PowerShellの仕様に合わせ、-h や --help も明示的にスイッチとして受け取れるよう定義
    [switch]$h,
    [switch]$help
)

# ヘルプ引数が指定された場合は説明を表示して終了する
if ($h -or $help) {
    Get-Help $PSCommandPath
    return
}

# コンソール入出力を UTF-8(BOMなし) に統一
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$originalInputEncoding = [Console]::InputEncoding
$originalOutputEncoding = [Console]::OutputEncoding
[Console]::InputEncoding = $utf8NoBom
[Console]::OutputEncoding = $utf8NoBom

# シリアルポートに接続し、オブジェクトを返却する関数
function Connect-SerialPort {
    param (
        [string]$Name,
        [int]$Baud,
        [int]$Attempts,
        [int]$IntervalSec
    )

    $sp = New-Object System.IO.Ports.SerialPort($Name, $Baud, "None", 8, "One")
    $sp.ReadTimeout = 100

    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            Write-Host "[$i/$Attempts] $Name に接続を試みています..." -ForegroundColor Cyan
            $sp.Open()
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $sp.Encoding = $utf8NoBom
            return $sp
        } catch {
            Write-Warning "接続に失敗しました: $_"
            if ($i -lt $Attempts) {
                Write-Host "${IntervalSec} 秒後に再試行します..." -ForegroundColor Gray
                Start-Sleep -Seconds $IntervalSec
            }
        }
    }
    return $null
}

# 関数の呼び出し
$port = Connect-SerialPort -Name $PortName -Baud $BaudRate -Attempts $MaxAttempts -IntervalSec $RetryIntervalSec

if ($port -eq $null) {
    Write-Error "上限回数（$MaxAttempts 回）に達したため、接続を断念しました。"
    return
}

# 接続成功後のメイン処理
Clear-Host
Write-Host "=== $PortName ($BaudRate bps) に接続しました ===" -ForegroundColor Green
Write-Host ("ローカルエコー: " + ($(if ($LocalEcho) { "ON" } else { "OFF" }))) -ForegroundColor Cyan
Write-Host "※ 終了するには [Ctrl + C] を押してください`n" -ForegroundColor Yellow

# UTF-8文字単位（サロゲートペア考慮）でキー入力を組み立てるバッファ
class Utf8KeyUnitBuffer {
    hidden [int]$PendingHighSurrogate = -1
    hidden [System.Collections.Generic.Queue[string]]$ReadyUnits = [System.Collections.Generic.Queue[string]]::new()

    [void] AddKeyChar([char]$ch) {
        if ([char]::IsHighSurrogate($ch)) {
            if ($this.PendingHighSurrogate -ne -1) {
                # 連続して高位サロゲートが来た場合は前の不正ペアを置換文字化
                $this.ReadyUnits.Enqueue([string][char]0xFFFD)
            }
            $this.PendingHighSurrogate = [int]$ch
            return
        }

        if ([char]::IsLowSurrogate($ch)) {
            if ($this.PendingHighSurrogate -ne -1) {
                $unit = [string]::new([char[]]@([char]$this.PendingHighSurrogate, $ch))
                $this.ReadyUnits.Enqueue($unit)
                $this.PendingHighSurrogate = -1
            } else {
                # 単独低位サロゲートは不正なので置換文字化
                $this.ReadyUnits.Enqueue([string][char]0xFFFD)
            }
            return
        }

        # BMP通常文字
        if ($this.PendingHighSurrogate -ne -1) {
            # ぶら下がった高位サロゲートを置換文字化
            $this.ReadyUnits.Enqueue([string][char]0xFFFD)
            $this.PendingHighSurrogate = -1
        }
        $this.ReadyUnits.Enqueue([string]$ch)
    }

    [void] FlushInvalidPending() {
        if ($this.PendingHighSurrogate -ne -1) {
            $this.ReadyUnits.Enqueue([string][char]0xFFFD)
            $this.PendingHighSurrogate = -1
        }
    }

    [bool] TryDequeueUnit([ref]$unit) {
        if ($this.ReadyUnits.Count -gt 0) {
            $unit.Value = $this.ReadyUnits.Dequeue()
            return $true
        }
        $unit.Value = $null
        return $false
    }
}

function Write-ReadyKeyUnits {
    param(
        [Utf8KeyUnitBuffer]$Buffer,
        [System.IO.Ports.SerialPort]$Port,
        [bool]$Echo
    )

    $u = $null
    while ($Buffer.TryDequeueUnit([ref]$u)) {
        $Port.Write($u)
        if ($Echo) {
            Write-Host $u -NoNewline
        }
    }
}

# 追加: キーバッファを初期化
$keyBuffer = [Utf8KeyUnitBuffer]::new()

# メインループ
try {
    while ($port.IsOpen) {
        if ($port.BytesToRead -gt 0) {
            $received = $port.ReadExisting()
            Write-Host $received -NoNewline
        }

        if ([Console]::KeyAvailable) {
            $keyInfo = [Console]::ReadKey($true)

            if ($keyInfo.Key -eq [ConsoleKey]::Enter) {
                # 改行前に不正な保留サロゲートを確定させる
                $keyBuffer.FlushInvalidPending()
                Write-ReadyKeyUnits -Buffer $keyBuffer -Port $port -Echo $LocalEcho.IsPresent

                $port.Write("`r`n")
                if ($LocalEcho) {
                    Write-Host ""
                }
            } else {
                if ($keyInfo.KeyChar -ne [char]0) {
                    $keyBuffer.AddKeyChar($keyInfo.KeyChar)
                    Write-ReadyKeyUnits -Buffer $keyBuffer -Port $port -Echo $LocalEcho.IsPresent
                }
            }
        }

        Start-Sleep -Milliseconds 10
    }
} catch {
    Write-Host "`n終了要求を受け付けました: $($_.Exception.Message)" -ForegroundColor Yellow
} finally {
    if ($port -ne $null -and $port.IsOpen) {
        $port.Close()
        $port.Dispose()
        Write-Host "=== ポートを安全に閉じました ===" -ForegroundColor Green
    }

    # コンソールエンコーディングを元に戻す
    [Console]::InputEncoding = $originalInputEncoding
    [Console]::OutputEncoding = $originalOutputEncoding
}
