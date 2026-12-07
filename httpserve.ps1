<#
.SYNOPSIS
    簡易ローカル HTTP サーバーを起動します。
.DESCRIPTION
    指定したポートとルートディレクトリで HTTP サーバーを起動し、
    ファイル閲覧・表示・ダウンロード機能を提供します。
.EXAMPLE
    .\httpserve.ps1 -Port 8080 -RootDirectory "C:\Web"
.EXAMPLE
    .\httpserve.ps1 -h
#>
param (
    [int]$Port = 8080,
    [string]$RootDirectory = $PWD.Path,
    [Alias("h")]
    [switch]$Help
)

# --- ヘルプ表示処理 (-h または -help 指定時) ---
if ($Help) {
    Write-Host @"

[ 簡易 HTTP サーバー (httpserve.ps1) ]

使用方法:
  .\httpserve.ps1 [-Port <ポート番号>] [-RootDirectory <ルートパス>] [-h|-Help]

パラメーター:
  -Port <int>           バインドするポート番号 (デフォルト: 8080)
  -RootDirectory <path> 公開するディレクトリのパス (デフォルト: カレントディレクトリ)
  -h, -Help             このヘルプメッセージを表示します

使用例:
  .\httpserve.ps1
  .\httpserve.ps1 -Port 3000
  .\httpserve.ps1 -Port 8080 -RootDirectory "D:\Shared"
"@ -ForegroundColor Cyan
    exit
}

# パスの正規化（相対パス指定にも対応）
$RootDirectory = (Resolve-Path -LiteralPath $RootDirectory).Path

# --- アクティブなすべてのIPv4アドレス（127.*, 169.254.*, 172.* を除外）を取得 ---
$ipList = Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object {
        $_.IPAddress -notlike "127.*" -and
        $_.IPAddress -notlike "169.254.*" -and
        $_.IPAddress -notlike "172.*"
    } |
    Select-Object -ExpandProperty IPAddress -Unique

if (-not $ipList) {
    $ipList = @("localhost")
}

# System.Web (HttpUtility) のロード確認
Add-Type -AssemblyName System.Web

# Ctrl+C 割り込み処理用 C# クラスの定義（Runspace非依存）
if (-not ([System.Management.Automation.PSTypeName]'HttpServerHelper').Type) {
    Add-Type -TypeDefinition @"
using System;
using System.Net.Sockets;

public static class HttpServerHelper {
    public static TcpListener Listener;
    public static bool IsRunning = true;

    public static void RegisterCancelHandler() {
        Console.CancelKeyPress += (sender, args) => {
            IsRunning = false;
            args.Cancel = true; // クリーンアップ完了までプロセスの即時強制終了を防止
            if (Listener != null) {
                try { Listener.Stop(); } catch {}
            }
        };
    }
}
"@
}

# エンコーディングの明示的定義 (BOMなし UTF-8)
$utf8Encoding = [System.Text.UTF8Encoding]::new($false)

# TCP Listenerの開始 (0.0.0.0 で全NICを待機)
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, $Port)
$listener.Start()

# C# 側に Listener インスタンスをセットしてハンドラー登録
[HttpServerHelper]::Listener = $listener
[HttpServerHelper]::IsRunning = $true
[HttpServerHelper]::RegisterCancelHandler()

Write-Host "HTTP サーバーを起動しました:" -ForegroundColor Green
Write-Host " Root Directory: $RootDirectory" -ForegroundColor Yellow
Write-Host " 共通エンコーディング: UTF-8" -ForegroundColor Yellow
Write-Host "`n以下のURLからアクセス可能です:" -ForegroundColor Cyan
foreach ($ip in $ipList) {
    Write-Host "   -> http://${ip}:${Port}/" -ForegroundColor Cyan
}
Write-Host "`n停止するには Ctrl + C を押してください..."

try {
    while ([HttpServerHelper]::IsRunning) {
        # 接続待機があるかチェック（非ブロッキング化）
        if (-not $listener.Pending()) {
            Start-Sleep -Milliseconds 100
            continue
        }

        try {
            $client = $listener.AcceptTcpClient()
        } catch {
            # Ctrl+C 等で Listener.Stop() が呼ばれた際にループを離脱
            break
        }
        
        try {
            $stream = $client.GetStream()
            $reader = [System.IO.StreamReader]::new($stream, $utf8Encoding)
            $writer = [System.IO.BinaryWriter]::new($stream)

            # リクエストラインの読み込み
            $requestLine = $reader.ReadLine()
            if ([string]::IsNullOrEmpty($requestLine)) {
                $client.Close()
                continue
            }

            # HTTPヘッダーのスキップ
            while (($header = $reader.ReadLine()) -and ($header.Length -gt 0)) {}

            # リクエストメソッドとURLの解析
            $parts = $requestLine.Split(' ')
            $method = $parts[0]
            $rawUrl = [System.Web.HttpUtility]::UrlDecode($parts[1])

            # クエリパラメータの解析 (?open=true)
            $isOpenMode = $false
            $urlPath = $rawUrl
            if ($rawUrl.Contains('?')) {
                $urlParts = $rawUrl.Split('?')
                $urlPath = $urlParts[0]
                if ($urlParts[1] -match "open=true") {
                    $isOpenMode = $true
                }
            }

            # ローカルパスの構築とセキュリティチェック（ディレクトリトラバーサル防止）
            $relativePath = $urlPath.TrimStart('/').Replace('/', [System.IO.Path]::DirectorySeparatorChar)
            $targetPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($RootDirectory, $relativePath))
            Write-Host "[$method] $urlPath -> $targetPath" -ForegroundColor Gray -NoNewline

            if (-not $targetPath.StartsWith($RootDirectory, [System.StringComparison]::OrdinalIgnoreCase)) {
                # ルートディレクトリ外へのアクセス拒否 (403)
                $bodyBytes = $utf8Encoding.GetBytes("403 Forbidden")
                $headerStr = "HTTP/1.1 403 Forbidden`r`nContent-Length: $($bodyBytes.Length)`r`nContent-Type: text/plain; charset=utf-8`r`nConnection: close`r`n`r`n"
                $writer.Write($utf8Encoding.GetBytes($headerStr))
                $writer.Write($bodyBytes)
                $client.Close()
                Write-Host " -> [403 Forbidden]" -ForegroundColor Red
                continue
            }
            
            Write-Host " -> [200 OK]" -ForegroundColor Green

            if (Test-Path -LiteralPath $targetPath -PathType Container) {
                # --- ディレクトリ一覧の生成 ---
                $items = Get-ChildItem -LiteralPath $targetPath | Sort-Object { -not $_.PSIsContainer }, Name
                $parentUrl = if ($urlPath.Trim('/') -ne '') {
                    $tmp = $urlPath.TrimEnd('/')
                    $tmp.Substring(0, $tmp.LastIndexOf('/')) + '/'
                } else { $null }

                $html = @"
<!DOCTYPE html>
<html lang="ja">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Index of $([System.Web.HttpUtility]::HtmlEncode($urlPath))</title>
    <style>
        * { box-sizing: border-box; }
        body {
            font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
            line-height: 1.5;
            margin: 0;
            padding: 16px;
            color: #333;
            background-color: #fff;
        }
        h2 {
            font-size: 1.25rem;
            margin-top: 0;
            margin-bottom: 12px;
            word-break: break-all;
        }
        hr {
            border: 0;
            border-top: 1px solid #e0e0e0;
            margin: 12px 0;
        }
        ul {
            list-style-type: none;
            padding-left: 0;
            margin: 0;
        }
        li {
            padding: 8px 0;
            border-bottom: 1px solid #f0f0f0;
            display: flex;
            align-items: center;
            flex-wrap: wrap;
            gap: 8px;
        }
        .btn-open {
            display: inline-flex;
            align-items: center;
            justify-content: center;
            background-color: #007bff;
            color: white;
            text-decoration: none;
            padding: 4px 10px;
            border-radius: 4px;
            font-size: 0.85rem;
            font-weight: bold;
            min-height: 32px;
        }
        .btn-open:hover { background-color: #0056b3; }
        .item-link {
            word-break: break-all;
            text-decoration: none;
            font-size: 0.95rem;
        }
        .dir { font-weight: bold; color: #1d6f8a; }
        .file { color: #333; }
        .dir:hover, .file:hover { text-decoration: underline; }

        @media (max-width: 600px) {
            body { padding: 12px; }
            h2 { font-size: 1.1rem; }
            li { padding: 10px 0; }
            .btn-open {
                padding: 6px 12px;
                font-size: 0.9rem;
            }
            .item-link { font-size: 1rem; }
        }
    </style>
</head>
<body>
    <h2>Index of $([System.Web.HttpUtility]::HtmlEncode($urlPath))</h2>
    <hr>
    <ul>
"@
                if ($parentUrl -ne $null) {
                    if ($parentUrl -eq '') { $parentUrl = '/' }
                    $html += "        <li>📁 <a class='item-link dir' href='$parentUrl'>[ 上のディレクトリへ ]</a></li>`n"
                }

                foreach ($item in ($items | Where-Object { $_.PSIsContainer })) {
                    $itemUrl = ($urlPath.TrimEnd('/') + '/' + [System.Web.HttpUtility]::UrlEncode($item.Name) + '/')
                    $html += "        <li>📁 <a class='item-link dir' href='$itemUrl'>$([System.Web.HttpUtility]::HtmlEncode($item.Name))/</a></li>`n"
                }

                foreach ($item in ($items | Where-Object { -not $_.PSIsContainer })) {
                    $encodedName = [System.Web.HttpUtility]::UrlEncode($item.Name)
                    $fileUrl = ($urlPath.TrimEnd('/') + '/' + $encodedName)
                    $openUrl = $fileUrl + "?open=true"
                    
                    $html += "        <li><a class='btn-open' href='$openUrl' target='_blank'>Open</a>📄 <a class='item-link file' href='$fileUrl'>$([System.Web.HttpUtility]::HtmlEncode($item.Name))</a></li>`n"
                }

                $html += @"
    </ul>
    <hr>
</body>
</html>
"@
                $bodyBytes = $utf8Encoding.GetBytes($html)
                $headerStr = "HTTP/1.1 200 OK`r`nContent-Type: text/html; charset=utf-8`r`nContent-Length: $($bodyBytes.Length)`r`nConnection: close`r`n`r`n"
                $writer.Write($utf8Encoding.GetBytes($headerStr))
                $writer.Write($bodyBytes)

            } elseif (Test-Path -LiteralPath $targetPath -PathType Leaf) {
                # --- ファイルのレスポンス（ストリーム送信: 2GB超対応） ---
                $fileInfo = Get-Item -LiteralPath $targetPath
                $fileName = $fileInfo.Name
                $fileLength = [int64]$fileInfo.Length

                if ($isOpenMode) {
                    $disposition = "inline"
                    $contentType = switch ([System.IO.Path]::GetExtension($targetPath).ToLower()) {
                        ".html" { "text/html; charset=utf-8" }
                        ".htm"  { "text/html; charset=utf-8" }
                        ".txt"  { "text/plain; charset=utf-8" }
                        ".png"  { "image/png" }
                        ".jpg"  { "image/jpeg" }
                        ".jpeg" { "image/jpeg" }
                        ".gif"  { "image/gif" }
                        ".pdf"  { "application/pdf" }
                        ".json" { "application/json; charset=utf-8" }
                        default { "application/octet-stream" }
                    }
                } else {
                    $disposition = "attachment; filename*=UTF-8''" + [System.Uri]::EscapeDataString($fileName)
                    $contentType = "application/octet-stream"
                }

                $headerStr = "HTTP/1.1 200 OK`r`nContent-Type: $contentType`r`nContent-Disposition: $disposition`r`nContent-Length: $fileLength`r`nConnection: close`r`n`r`n"
                $writer.Write($utf8Encoding.GetBytes($headerStr))
                $writer.Flush()

                $buffer = New-Object byte[] (1024 * 1024 * 32) # 32MB
                $fileStream = [System.IO.File]::OpenRead($targetPath)
                try {
                    while (($read = $fileStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        $writer.Write($buffer, 0, $read)
                    }
                } finally {
                    $writer.Flush()
                    $fileStream.Dispose()
                }

            } else {
                # 404 Not Found
                $bodyBytes = $utf8Encoding.GetBytes("404 Not Found")
                $headerStr = "HTTP/1.1 404 Not Found`r`nContent-Length: $($bodyBytes.Length)`r`nContent-Type: text/plain; charset=utf-8`r`nConnection: close`r`n`r`n"
                $writer.Write($utf8Encoding.GetBytes($headerStr))
                $writer.Write($bodyBytes)
            }

            $writer.Flush()
        } catch {
            if ([HttpServerHelper]::IsRunning) {
                Write-Error $_
            }
        } finally {
            if ($null -ne $client) {
                $client.Close()
            }
        }
    }
} finally {
    try { $listener.Stop() } catch {}
    Write-Host "`nサーバーを正常に停止しました。" -ForegroundColor Green
}