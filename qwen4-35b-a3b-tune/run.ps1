# Online launcher (ASCII only on purpose): downloads tune.ps1 and runs it.
# Usage in PowerShell:
#   irm https://raw.githubusercontent.com/mrxxaxx/video-scripts/main/qwen4-35b-a3b-tune/run.ps1 | iex
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$u = 'https://raw.githubusercontent.com/mrxxaxx/video-scripts/main/qwen4-35b-a3b-tune/tune.ps1'
$bytes = (New-Object Net.WebClient).DownloadData($u)
$code = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
& ([scriptblock]::Create($code))
