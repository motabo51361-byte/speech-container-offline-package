# Azure AI Speech 離線套件建置與部署指南

在可連網的 Windows 電腦執行 [`build-speech-offline-package.ps1`](./build-speech-offline-package.ps1)（v2.0.6），選擇語音服務及模型，製作可在 Windows 或 Linux 主機部署的離線套件。目標主機使用套件內的授權，應用程式直接連線至容器。

| 你要做的事 | 從這裡開始 |
| --- | --- |
| 第一次製作套件 | [準備建置機](#準備建置機) → [開始建置](#開始建置) |
| 選擇辨識語言、合成語音或自訂模型 | [選擇服務與語言](#選擇服務與語言) · [取得自訂模型](#取得自訂模型) |
| 查看選項和預設值 | [建置參數](#建置參數) · `.\build-speech-offline-package.ps1 -Help` |
| 使用既有工作目錄完成中斷的建置 | [接續建置](#接續建置) |
| 確認版本、授權效期及交付檔案 | [建置結果](#建置結果) · [交付套件](#交付套件) |
| 在離線主機啟動服務 | [部署前設定](#部署前設定) → [Windows 部署](#windows-部署) 或 [Linux 部署](#linux-部署) → [功能驗收](#功能驗收) |
| 維護線上服務 | [授權與使用量紀錄](#授權與使用量紀錄) · [更新與回復](#更新與回復) · [疑難排解](#疑難排解) |

## 第一次建置

### 準備建置機

1. 依 [Microsoft Speech 容器說明](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/speech-container-overview)申請離線容器使用資格，準備已設定離線承諾用量方案的 Speech 資源。在 [Azure 入口網站](https://portal.azure.com/)的「金鑰與端點」取得資源金鑰及 HTTPS 計費端點。請使用同一資源的金鑰及端點。
2. 在 Windows x64 電腦準備 Windows PowerShell 5.1 或 PowerShell 7、[Docker Desktop](https://docs.docker.com/desktop/setup/install/windows-install/)、Docker Compose 和 Windows 的 `tar.exe`。啟動 Docker Desktop 並切換為 Linux 容器模式。
3. 從 GitHub 的[腳本頁面](./build-speech-offline-package.ps1)按 **Download raw file** 下載腳本。在該目錄開啟 PowerShell。另選本機磁碟上的目錄存放建置資料，例如 `D:\SpeechBuild`，避開 Git 儲存庫及同步資料夾。預留映像 TAR、模型、驗證副本、壓縮檔和解壓查驗所需的空間，Docker 本身也需要磁碟空間。

執行下列檢查。第一行應顯示 `linux`，其餘指令應顯示版本。若找不到 Docker，請先看[安裝附錄](#附錄-安裝-docker-desktop)。

```powershell
docker info --format '{{.OSType}}'
docker compose version
tar.exe --version
```

### 開始建置

```powershell
.\build-speech-offline-package.ps1 -BuildRoot D:\SpeechBuild
```

1. 選擇服務。每次產生一份套件，部署多種語言時請分批建置。在 STT 語言或 NTTS 語音選單輸入序號或名稱。按 `A` 可顯示全部選項，Enter 選擇第一項。若 MCR 提供相應的穩定版，STT 優先列出 `zh-TW`，NTTS 優先列出 `en-US-AriaNeural`。Custom STT 請先[準備模型](#取得自訂模型)。
2. 選擇部署端主機連接埠，預設為 `5000`。若已用參數或環境變數提供授權金鑰，未指定 `-Port` 會直接使用預設值。同一台主機若有多個服務，請分別指定不同的連接埠和容器名稱。
3. 確認端點來自正確的 Azure 資源，再依序輸入 HTTPS 計費端點與金鑰。端點只填根網址，不含帳密、API 路徑或查詢字串。請勿將金鑰寫入腳本、命令列、README 或版本庫。
4. 記下 Build ID。看到 `READY` 後依畫面路徑[準備交付](#交付套件)。若發生錯誤，請保留工作目錄並查閱 `Log`。

省略 `-BuildRoot` 時，腳本在目前 PowerShell 目錄建立 `.speech-v2` 及 `archive`。直接執行會開啟新批次。若要沿用同一批的檔案，請看[接續建置](#接續建置)。

### 選擇服務與語言

| 服務 | `-Container` | 如何選擇模型 |
| --- | --- | --- |
| [語音轉文字](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/speech-container-stt)（STT） | `speech-to-text` | 選擇辨識語言，例如 `zh-TW` 或 `en-US`。語言模型隨映像提供。 |
| [自訂語音轉文字](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/speech-container-cstt)（Custom STT） | `custom-speech-to-text` | 另備自訂或基礎模型的 Model ID 及模型資源。 |
| [神經文字轉語音](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/speech-container-ntts)（NTTS） | `neural-text-to-speech` | 依合成語音選擇映像，例如 `en-US-AriaNeural`。 |

以下是獨立的新建置範例，請擇一執行。指定語言或語音時，實際可用的映像以 Microsoft Container Registry（MCR）為準。可查閱 [STT 標籤](https://mcr.microsoft.com/v2/azure-cognitive-services/speechservices/speech-to-text/tags/list)、[Custom STT 標籤](https://mcr.microsoft.com/v2/azure-cognitive-services/speechservices/custom-speech-to-text/tags/list)及 [NTTS 標籤](https://mcr.microsoft.com/v2/azure-cognitive-services/speechservices/neural-text-to-speech/tags/list)。

**繁體中文語音辨識，主機連接埠 5000**

```powershell
.\build-speech-offline-package.ps1 -BuildRoot D:\SpeechBuild -Container speech-to-text -Locale zh-TW -Port 5000
```

**英文語音辨識，主機連接埠 5001**

```powershell
.\build-speech-offline-package.ps1 -BuildRoot D:\SpeechBuild -Container speech-to-text -Locale en-US -Port 5001
```

**英文語音合成，主機連接埠 5002**

```powershell
.\build-speech-offline-package.ps1 -BuildRoot D:\SpeechBuild -Container neural-text-to-speech -Voice en-US-AriaNeural -Port 5002
```

### 取得自訂模型

[Microsoft 的 Custom STT 離線流程](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/speech-container-cstt)需要兩個 Speech 資源。請先區分用途，再準備各自的金鑰及端點。

| 用途 | Azure 資源 | 所需資訊 |
| --- | --- | --- |
| 下載模型 | 模型所屬的 S0 或 Speech to Text Custom 承諾用量資源 | `SPEECH_MODEL_KEY`、`SPEECH_MODEL_ENDPOINT_URI`、`SPEECH_MODEL_ID` |
| 取得離線授權 | 已核准的 DC0 離線承諾用量資源 | `SPEECH_LICENSE_KEY`、`SPEECH_LICENSE_ENDPOINT_URI` |

1. 在 [Speech Studio](https://speech.microsoft.com/portal) 選定模型所屬的資源，進入 **Custom speech**，開啟相應語言的專案。
2. 在 **Train custom models** 開啟訓練成功的模型，複製詳細頁的 **Model ID**。專案 ID、部署 Endpoint ID 及呼叫網址的 `cid` 都不能代替它。若模型已複製至其他資源，請使用目標資源內的新 ID。
3. 若使用基礎模型，可依[取得基礎模型 ID](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/speech-container-cstt#get-the-model-id)的 `BaseModelLocale` 查詢方式，從該資源可用的清單選擇模型。
4. 在 Azure 入口網站取得兩個資源各自的金鑰與端點。模型端點請使用資源的「金鑰與端點」值。將範例中的 `<model-id>` 換成實際 ID，並調整語言。

```powershell
.\build-speech-offline-package.ps1 -BuildRoot D:\SpeechBuild -Container custom-speech-to-text -ModelId '<model-id>' -Locale zh-TW -Port 5003
```

預設容器名稱分別為 `azure-ai-speech-stt-<語言代碼>`（例如 `azure-ai-speech-stt-zh-tw`）、`azure-ai-speech-custom-stt` 與 `azure-ai-speech-ntts`。若同一台主機有重複的名稱，建置時請以 `-RuntimeContainerName speech-custom-a` 等唯一名稱區分。變更連接埠不會改變容器名稱。

### 沿用本機檔案

- **有本機 MCR 映像**。用 `docker image ls` 確認完整的來源映像及標籤，加入 `-UseLocalImage -Tag '<tag>'` 可跳過拉取。省略 `-Tag` 將使用本機 `latest`，STT 對應 `en-US`，NTTS 對應 `en-US-AriaNeural`。若要沿用繁體中文 STT，請明確指定本機對應的版本標籤，例如 `-UseLocalImage -Tag 5.5.0-amd64-zh-tw`。部署用的 `speech-offline` 標籤與 MCR 來源標籤不同。
- **有完整的 Custom STT 模型**。加上 `-SkipCustomModelDownload -ModelsPath D:\SpeechModels`，腳本會複製模型至獨立的建置目錄，無須提供模型資源的金鑰及端點。未指定 `-ModelsPath` 時，來源為 `<BuildRoot>\azure-ai-speech\models`。每個目錄只放一組相符的模型，排除連結、暫存檔與任何憑證。

這兩種做法仍會開啟新批次並連線取得離線授權。已有同批次完整資料時，可改用下列本機接續方式。

## 接續建置

若下載已完成，但驗收或封裝中斷，請保留該批次的建置紀錄、映像 TAR、授權、模型和驗證副本。`-BuildRoot` 指向包含 `.speech-v2` 的上一層。

```text
.speech-v2/
  builder.lock      同一根目錄的建置鎖
  <Build ID>/
    build.json
    image.json
    package/
      archive/
      azure-ai-speech/
        license/license.dat
        models/     僅 Custom STT
  local-<Build ID>/ 驗證副本
    models.json     離線實測成功後建立
```

先列出建置批次。

```powershell
$root = 'D:\SpeechBuild'
Get-ChildItem -LiteralPath (Join-Path $root '.speech-v2') -Directory -Force |
    Where-Object { $_.Name -match '^\d{8}_\d{6}_[a-f0-9]{8}$' } |
    Select-Object Name, LastWriteTime
```

在同一個 PowerShell 視窗執行，將範例 ID 換成上方列出的名稱。

```powershell
.\build-speech-offline-package.ps1 -BuildRoot $root -RecoverLocal 20260508_150000_1a2b3c4d
```

`-Resume` 與 `-RecoverLocal` 擇一使用，請用與原批次相同版本的腳本。接續會核對原始設定、映像和檔案，無須提供金鑰。若 Docker 快取已移除，可從該批次的映像 TAR 還原。只有 `local-<Build ID>` 驗證副本無法接續。缺件時請先找回原始檔案，接續不會補下載或更新授權。若要變更語言、映像、模型或取得新的授權，請另建批次。

成功清理後，原工作目錄已移除。若只持有 `.tar.gz` 及校驗檔，請直接依[部署前設定](#部署前設定)操作。

## 建置參數

執行 `.\build-speech-offline-package.ps1 -Help` 可查看指令格式及範例。下列選項適用於新建置及接續。

| 參數 | 用途 |
| --- | --- |
| `-Help` | 顯示說明後結束，無須啟動 Docker。 |
| `-BuildRoot` | 本機磁碟上的建置根目錄，預設為目前的 PowerShell 目錄。同一目錄同時只執行一個建置。 |
| `-RecoverLocal`、`-Resume` | 指定本機既有 Build ID。 |
| `-MinFreeGB` | 啟動前的可用空間門檻，預設 10 GiB。封裝另需壓縮及解壓空間。 |
| `-ReadyTimeoutSeconds` | 等待離線驗證容器就緒的秒數，預設 300。 |
| `-KeepDockerImage` | 成功後保留建置機內的 Docker 映像。 |

以下為新建置的選項。

| 參數 | 用途 |
| --- | --- |
| `-Container` | `speech-to-text`、`custom-speech-to-text` 或 `neural-text-to-speech`。 |
| `-Locale`、`-Voice` | 指定辨識語言或合成語音。請與實際模型相符。 |
| `-Tag`、`-Image` | 擇一指定映像標籤或該服務的官方完整 MCR 映像名稱（含標籤）。`-Tag` 的別名為 `-ImageTag`。未指定時，STT 和 NTTS 依選擇查詢 MCR 的最新穩定版，Custom STT 使用 `latest`。 |
| `-UseLocalImage` | 使用建置機已存在的來源映像。 |
| `-Port`、`-RuntimeContainerName` | 指定交付的 Compose 主機連接埠（1–65535）及容器名稱。容器內固定使用 5000。 |
| `-Memory`、`-Cpus` | 設定容器資源上限。STT 和 Custom STT 預設 `8g`、4 個 CPU，NTTS 預設 `16g`、8 個 CPU。 |
| `-LicenseEndpointUri`、`-LicenseKey` | 離線授權資源的 HTTPS 計費端點與 `SecureString` 金鑰。`-LicenseEndpointUri` 的別名為 `-Endpoint`。 |
| `-ModelEndpointUri`、`-ModelKey`、`-ModelId` | Custom STT 的模型資源端點、`SecureString` 金鑰及模型 ID。 |
| `-SkipCustomModelDownload`、`-ModelsPath` | 複製既有 Custom STT 模型，略過模型下載。 |
| `-MaxAttempts`、`-RetryDelaySeconds` | 映像拉取、模型下載與授權下載各自的嘗試上限（預設 3 次）和首次重試間隔（預設 60 秒）。僅對可辨識的暫時性錯誤重試，後續間隔加倍，並考慮服務回報的 `Retry-After`。 |
| `-LicenseDownloadTimeoutMinutes` | 下載離線授權的等待上限，預設 15 分鐘。 |
| `-ModelDownloadTimeoutMinutes` | 下載 Custom STT 模型的等待上限，預設 60 分鐘。 |

參數優先於環境變數。自動化可透過受控的程序環境提供 `SPEECH_LICENSE_ENDPOINT_URI` 及 `SPEECH_LICENSE_KEY`。Custom STT 另可提供 `SPEECH_MODEL_ENDPOINT_URI`、`SPEECH_MODEL_KEY` 和 `SPEECH_MODEL_ID`。避免將金鑰長期保留在系統環境變數中。具 Docker 管理權限的人員可能在下載容器存在時看到金鑰。若提示暫時容器移除失敗，請依錯誤訊息確認並移除該容器，避免留下金鑰。

## 建置結果

建置依序檢查執行環境、固定映像及 TAR、取得必要模型與授權、核對檔案、啟動臨時容器做離線實測，最後封裝並核對 SHA-256。

驗證容器只連接 Docker 內部隔離網路。腳本在 `127.0.0.1` 使用臨時連接埠。若 Docker 未發布隔離網路的連接埠，腳本會透過 `docker exec` 和容器內的 Bash 連到同一服務，仍維持網路隔離。測試後移除驗證容器與網路。

STT 與 Custom STT 透過 WebSocket 送出靜音 WAV，檢查是否收到有效的最終辨識狀態。靜音測試收到 `NoMatch` 是正常結果。NTTS 合成測試語句並檢查 WAV 音訊。辨識準確度與音質請在部署後使用實際樣本驗收。

| 畫面狀態 | 如何判讀 |
| --- | --- |
| `RUN`、`OK`、`LOCAL` | 執行中、步驟完成或使用本機檔案。`RX` 是容器接收的網路流量，`files saved` 是寫入磁碟的非空檔案數。兩者都無法直接換算成完成百分比。 |
| `CHECK` | 下載容器以非零代碼結束，仍有授權檔可供離線驗證。請等候最終結果。 |
| `LIC` | 容器回報的授權到期資訊及剩餘天數。詳見[授權管理](#授權與使用量紀錄)。 |
| `CLEAN`、`KEEP`、`WARN` | 依訊息判斷映像或工作區已清除、保留或清理未完成。 |
| `READY` | 套件通過驗證，可依顯示的路徑準備交付。 |
| `FAIL`、`ERROR` | 建置未完成。保留工作資料，依日誌排查。 |

### 建置後的清理

全新建置、`-RecoverLocal` 和 `-Resume` 都會在離線實測、封裝、套件驗證與報告寫入成功後，移除當次的 `<Build ID>` 和 `local-<Build ID>` 目錄。交付檔案、報告和日誌保留在 `archive`。

- 若 `.speech-v2` 內只剩零位元組的 `builder.lock`，腳本會釋放鎖定、刪除鎖檔，再移除空目錄。畫面會顯示 `Removed empty .speech-v2.`。下次建置會自動重建。
- 若還有其他批次或檔案，包括隱藏檔案，腳本會保留工作目錄、鎖檔及其他資料。
- 建置或驗證失敗時，保留工作資料以供排查或接續。若出現 `WARN Workspace cleanup incomplete`，請查看日誌，確認檔案是否被占用。若其他建置正在使用鎖檔，請等候該建置完成，不要手動刪除鎖檔。

若未指定 `-KeepDockerImage`，腳本也會嘗試移除部署標籤及本批次拉取的 MCR 標籤。`-UseLocalImage` 沿用的 MCR 標籤會保留。若映像仍有容器引用或有其他標籤，Docker 可能繼續保留映像。建置機的驗證容器只供測試，請另外在目標主機部署服務。

### 交付套件

依 `READY` 下方實際路徑，將同一批次的檔案複製到獨立的交付目錄。

| 檔案 | 用途 |
| --- | --- |
| `package-azure-ai-…-container-<Build ID>.tar.gz` | 部署必需。包括映像 TAR、Compose、授權與必要的 Custom STT 模型。請保留原檔名。 |
| `SHA256SUMS.txt` | 部署必需。若實際產生 `SHA256SUMS-<Build ID>.txt`，只將交付副本改名為 `SHA256SUMS.txt`。 |
| `package-info-<Build ID>.txt` | 建議交付。供核對映像、模型、語言或語音、套件雜湊與授權效期。 |
| `log-local-<Build ID>.log` | 建置機留存，供故障排查。 |

核對 TXT 報告中的 `[Container image]`、`[Model]` 和 `[License]`。映像標籤和模型版本各自記錄，模型未提供版本時顯示 `Not reported`。接續同一批次時，若報告僅有產生報告的腳本版本、剩餘天數或基準日不同，腳本會保留原報告，另存日期後綴的 TXT。交付時請以 `Report` 顯示的路徑為準。

套件含授權，請限制存取並透過可信媒體傳輸。若校驗檔及壓縮檔可能同時遭到竄改，另向建置人員核對雜湊值。請勿將金鑰、授權、模型或交付套件提交到版本庫。

## 部署前設定

以下兩個平台的範例都要求先驗證套件，解壓到新的版本目錄，再確認設定。解壓後應有以下內容。

```text
archive/
  oci-azure-ai-speech-to-text-zh-tw.tar   以繁體中文 STT 為例
  run-disconnected-container-docker-compose.yaml
azure-ai-speech/
  license/
  output/
  models/         僅 Custom STT
```

1. 在**版本目錄**執行 Compose 並保留 [`--project-directory .`](https://docs.docker.com/reference/cli/docker/compose/)，讓掛載路徑從版本目錄解析。請勿切到 `archive` 才啟動。
2. 交付設定使用外部 Docker 網路 `meebot`。先用 `docker network ls` 確認，只有在網路尚未建立且要使用此設定時，才執行 `docker network create meebot`。
3. 首次啟動前檢查 `archive/run-disconnected-container-docker-compose.yaml` 的主機 IP、連接埠、容器名稱、CPU 及記憶體限制。若只供本機呼叫，將 `'5000:5000'` 改成 `'127.0.0.1:5000:5000'`。使用其他連接埠時請保留原本的主機連接埠。Docker 在未指定主機 IP 時預設會[發布至所有主機介面](https://docs.docker.com/engine/network/port-publishing/)。如需提供內網服務，請限制可連線的來源。
4. 下方範例載入同一套件的映像 TAR，檢查 `speech-offline:` 後的標籤與 Image ID 前 12 碼是否相符。請另與 TXT 報告比對完整 Image ID。Compose 設定為 `pull_policy: never` 及 `restart: always`，啟動時使用本機映像，Docker 重新啟動時會嘗試恢復服務。

## Windows 部署

準備支援 Linux 容器的 Docker Desktop、Docker Compose 及 `tar.exe`。以下以 PowerShell 操作。將 `$SourceDir` 換成交付目錄，`$ReleaseDir` 換成該批次專用的新目錄。若出現錯誤，先排除問題再繼續。

```powershell
$SourceDir = 'E:\Speech'
$ReleaseDir = 'C:\Speech\releases\20260508_150000_1a2b3c4d'
$ComposeFile = '.\archive\run-disconnected-container-docker-compose.yaml'
& {
    $ErrorActionPreference = 'Stop'
    New-Item -ItemType Directory -Path $ReleaseDir | Out-Null
    Set-Location -LiteralPath $ReleaseDir
    Copy-Item -LiteralPath (Join-Path $SourceDir 'SHA256SUMS.txt') -Destination .
    $lines = @(Get-Content -LiteralPath .\SHA256SUMS.txt -Encoding UTF8)
    $pattern = '^([A-Fa-f0-9]{64})  (package-azure-ai-[A-Za-z0-9_-]+-container-[A-Za-z0-9_-]+\.tar\.gz)$'
    if ($lines.Count -ne 1 -or $lines[0] -cnotmatch $pattern) {
        throw 'SHA256SUMS.txt 必須包含一筆有效紀錄。'
    }
    $expected = $Matches[1]
    $package = $Matches[2]
    Copy-Item -LiteralPath (Join-Path $SourceDir $package) -Destination .
    if ((Get-FileHash -LiteralPath $package -Algorithm SHA256).Hash -ne $expected) {
        throw 'SHA256 不符，已停止解壓。'
    }
    tar.exe -xzf $package
    if ($LASTEXITCODE -ne 0) { throw '套件解壓失敗。' }
    $images = @(Get-ChildItem -LiteralPath .\archive -File -Filter 'oci-azure-ai-*.tar')
    if ($images.Count -ne 1) { throw '應有一個映像 TAR。' }
    docker load -i ($images[0].FullName)
    if ($LASTEXITCODE -ne 0) { throw '映像載入失敗。' }
    docker compose --project-directory . -f $ComposeFile config --quiet
    if ($LASTEXITCODE -ne 0) { throw '請檢查 Compose 設定。' }
    $image = docker compose --project-directory . -f $ComposeFile config --images
    if ($LASTEXITCODE -ne 0 -or $image -cnotmatch '^speech-offline:[0-9a-f]{12}$') {
        throw '請檢查 Compose 的映像標籤。'
    }
    $imageId = docker image inspect --format '{{.Id}}' $image
    if ($LASTEXITCODE -ne 0 -or $imageId -cnotmatch '^sha256:[0-9a-f]{64}$' -or
        $image -cne ('speech-offline:' + $imageId.Substring(7,12))) {
        throw '映像 ID 與標籤不符。'
    }
    Write-Host "Image ID = $imageId"
}
```

依[部署前設定](#部署前設定)確認網路、Compose 和映像。以下以主機連接埠 5000 為例，請改成實際設定。若正在更新，先看[更新與回復](#更新與回復)。

```powershell
Set-Location -LiteralPath $ReleaseDir
$HostPort = 5000
docker compose --project-directory . -f $ComposeFile up -d --pull never
docker compose --project-directory . -f $ComposeFile ps -a
(Invoke-WebRequest -UseBasicParsing "http://127.0.0.1:$HostPort/ready").StatusCode
```

服務初始化可能需要幾分鐘。等 `/ready` 回傳 `200` 後，進行[功能驗收](#功能驗收)。若持續無回應，請執行 `docker compose --project-directory . -f $ComposeFile logs --tail 100`。

## Linux 部署

準備 x86-64 主機、Docker Engine、Docker Compose 外掛、Bash 4 以上、GNU `sha256sum`、`tar`、`gzip` 和 `curl`。請改用實際的交付目錄及 Build ID，並在同一個 Bash 工作階段操作。

```bash
source_dir=/mnt/usb/Speech
release_dir="$HOME/speech/releases/20260508_150000_1a2b3c4d"
compose_file=./archive/run-disconnected-container-docker-compose.yaml
(
  set -euo pipefail
  umask 077
  mkdir -p -- "$(dirname "$release_dir")"
  mkdir -- "$release_dir"
  cd -- "$release_dir"
  cp -- "$source_dir/SHA256SUMS.txt" .
  mapfile -t sums < SHA256SUMS.txt
  [[ ${#sums[@]} == 1 ]] || { echo '清單必須只有一筆紀錄。' >&2; exit 1; }
  line=${sums[0]%$'\r'}
  pattern='^([a-fA-F0-9]{64})  (package-azure-ai-[A-Za-z0-9_-]+-container-[A-Za-z0-9_-]+\.tar\.gz)$'
  [[ $line =~ $pattern ]] || { echo 'SHA256SUMS.txt 格式錯誤。' >&2; exit 1; }
  package=${BASH_REMATCH[2]}
  cp -- "$source_dir/$package" .
  printf '%s\n' "$line" | sha256sum --check --strict -
  tar -xzf "$package"
  shopt -s nullglob
  images=(./archive/oci-azure-ai-*.tar)
  [[ ${#images[@]} == 1 ]] || { echo '應有一個映像 TAR。' >&2; exit 1; }
  docker load -i "${images[0]}"
  docker compose --project-directory . -f "$compose_file" config --quiet
  image=$(docker compose --project-directory . -f "$compose_file" config --images)
  [[ $image =~ ^speech-offline:[0-9a-f]{12}$ ]] || { echo '請檢查映像標籤。' >&2; exit 1; }
  image_id=$(docker image inspect --format '{{.Id}}' "$image")
  [[ $image_id =~ ^sha256:[0-9a-f]{64}$ && $image == "speech-offline:${image_id:7:12}" ]] ||
    { echo '映像 ID 與標籤不符。' >&2; exit 1; }
  printf 'Image ID = %s\n' "$image_id"
)
```

確認校驗結果為 `OK`，解壓與載入成功，再依[部署前設定](#部署前設定)處理網路和 Compose。容器必須可讀取 `/license` 和 Custom STT 的 `/usr/local/models`，並能寫入 `/output`。

### 設定 Linux 掛載權限

以下範例適用於目前帳號擁有版本目錄、檔案系統支援 `setfacl` 且未啟用 UID 重新映射的 Docker 主機。映像如果使用 `nonroot` 等帳號名稱，範例會在無網路的暫時容器執行 `id -u` 取得數字 UID。它不會啟動 Speech 服務。

若採 Rootless Docker 或啟用 [userns-remap](https://docs.docker.com/engine/security/userns-remap/)，請由管理員確認容器對應的主機 UID，依映射結果設定權限。啟用 SELinux 時也需檢查安全標籤。

```bash
(
  set -eu
  cd -- "$release_dir"
  image=$(docker compose --project-directory . -f "$compose_file" config --images)
  user_spec=$(docker image inspect --format '{{.Config.User}}' "$image")
  app_uid=${user_spec%%:*}
  if [[ ! $app_uid =~ ^[0-9]+$ ]]; then
    app_uid=$(docker run --rm --pull never --network none --entrypoint id "$image" -u)
  fi
  [[ $app_uid =~ ^[1-9][0-9]*$ ]] || { echo '請先確認容器對應的主機 UID。' >&2; exit 1; }
  dir=./azure-ai-speech
  mkdir -p -m 700 "$dir/output"
  setfacl -m "u:$app_uid:rwx" "$dir/output"
  setfacl -R -m "u:$app_uid:rX" "$dir/license"
  if [[ -d $dir/models ]]; then
    setfacl -R -m "u:$app_uid:rX" "$dir/models"
  fi
)
```

### 啟動 Linux 服務

若正在更新，先看[更新與回復](#更新與回復)。請調整主機連接埠，待 `/ready` 回傳 `200` 後進行驗收。

```bash
host_port=5000
cd -- "$release_dir" &&
  docker compose --project-directory . -f "$compose_file" up -d --pull never &&
  docker compose --project-directory . -f "$compose_file" ps -a
curl -fsS -o /dev/null -w '%{http_code}\n' "http://127.0.0.1:$host_port/ready"
```

若服務持續無回應，請在版本目錄執行 `docker compose --project-directory . -f "$compose_file" logs --tail 100`。

## 功能驗收

`/ready` 成功後，請用預計上線的語言和資料測試。下列指令可在 Windows 或 Linux 執行。進入離線環境前先備妥 [Speech CLI](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/spx-overview) 或應用程式使用的 Speech SDK。將範例連接埠和語言換成實際設定。

**STT 和 Custom STT** 使用 WebSocket。準備一段內容已知、含有實際說話聲的短錄音 `sample.wav`，格式為單聲道 16 kHz、16 位元 PCM。

```text
spx recognize --host ws://127.0.0.1:5000/ --key none --language zh-TW --file sample.wav
```

確認辨識出的句子與錄音相符。Custom STT 請加測專案詞彙。若建置時有提供模型 ID，請同時比對報告中的 `Model ID (input)` 與原始紀錄。

**NTTS** 使用 HTTP。以下範例對應英文語音套件。

```text
spx synthesize --host http://127.0.0.1:5002/ --key none --text "Hello, this is a speech test."
```

確認語音可播放，內容、語言與聲線符合預期。若以應用程式傳送 SSML，`voice name` 必須與載入的語音相符。最後從實際用戶端連線測試，確認防火牆及連接埠設定正確。

### 從應用程式連線

使用 Speech SDK 時，以容器的主機位址建立連線。使用 Azure 訂閱金鑰和區域初始化的用戶端會嘗試連線到雲端服務。請依套件報告的 `Host port` 調整以下網址。若用戶端與服務在不同主機，請將 `127.0.0.1` 改為服務主機的內網位址。

**C#**

```csharp
using Microsoft.CognitiveServices.Speech;

var recognition = SpeechConfig.FromHost(new System.Uri("ws://127.0.0.1:5000"));
var synthesis = SpeechConfig.FromHost(new System.Uri("http://127.0.0.1:5002"));
```

**Python**

```python
import azure.cognitiveservices.speech as speechsdk

recognition = speechsdk.SpeechConfig(host="ws://127.0.0.1:5000")
synthesis = speechsdk.SpeechConfig(host="http://127.0.0.1:5002")
```

## 授權與使用量紀錄

查閱建置時的 `LIC` 與 `package-info-<Build ID>.txt`，核對生效日、到期日和剩餘天數。日期取自離線容器的啟動日誌。若容器未回報日期，報告會在對應欄位顯示 `Not reported`。腳本不會用授權檔的建立時間推算生效日。

- `Days remaining` 為到期日減去 `As of` 基準日的日曆天數，最低為零。若到期時間沒有時區，採建置機本機日期並標示 `estimated`。報告中的天數只代表查驗當天。
- 部署時請核對主機時鐘和容器啟動日誌。服務能否使用以容器實際判定為準。請在到期前預留重新建置、轉運及驗收的時間。
- 容器將使用量紀錄寫入 `azure-ai-speech/output`。請定期備份每個版本的資料。可在主機查詢 `http://127.0.0.1:5000/records/usage-logs/`，依實際設定更換連接埠。詳見 [Microsoft 離線容器使用量紀錄](https://learn.microsoft.com/en-us/azure/ai-services/containers/disconnected-containers)。

## 更新與回復

1. 更新映像、模型或授權時，在建置機開啟新批次。將新套件解壓到獨立目錄，先按平台步驟完成校驗、映像載入、權限及網路檢查。保留舊版整個目錄及套件，確認舊版授權仍有效。請勿混用兩個版本的授權或模型。
2. 切換前確認新舊兩份 Compose 的主機連接埠及容器名稱，記下各自的目錄。停止流量，在**舊版目錄**執行下方的停止指令，備份該版 `output`。
3. 切換至**新版目錄**，依平台步驟執行 `up -d --pull never`，檢查 `/ready`、[功能驗收](#功能驗收)及使用量紀錄，通過後再恢復流量。
4. 若需回復，在**新版目錄**停止新版。切回**舊版目錄**，必要時重新載入該版 TAR，使用原 Compose 啟動，再次驗收。若舊版授權已過期，請重新建置有效套件。

Windows 和 Linux 都可在要停止的版本目錄執行以下指令。

```text
docker compose --project-directory . -f ./archive/run-disconnected-container-docker-compose.yaml down
```

## 疑難排解

| 現象 | 建議排查順序 |
| --- | --- |
| PowerShell 阻擋執行 | 確認下載來源及腳本內容後，依組織規範使用 `Unblock-File -LiteralPath .\build-speech-offline-package.ps1`。 |
| 找不到語言或聲線 | 先確認對應服務有可用的 MCR 標籤。STT 與 NTTS 的供應清單不同。若使用本機映像，請傳入相符的 `-Tag`。 |
| 下載授權失敗 | 檢查端點與金鑰是否來自同一個離線資源，並確認方案適用於所選容器。記下 Build ID、步驟及錯誤碼。 |
| 授權下載日誌出現 `exited:255` | 若已產生非空的 `license.dat`，腳本會繼續驗證。請查看後續離線服務和封裝結果，確認有顯示 `READY`。 |
| Custom STT 模型下載失敗 | 先核對模型 ID、模型所屬資源、語言與模型端點，再確認下載模型時使用該資源的金鑰。 |
| 校驗失敗 | 停止部署，核對同批次的校驗檔和壓縮檔，從可信來源重新複製。 |
| 啟動失敗或無法取得 `200` | 看 `ps -a` 與容器日誌，依序檢查映像 ID、`meebot`、掛載路徑、權限、授權效期、連接埠與可用記憶體。 |
| 部署成功但用戶端失敗 | 在主機測試，再檢查用戶端使用的主機 IP、連接埠和協定。遠端用戶端的 `127.0.0.1` 指向自己。 |

## 附錄 安裝 Docker Desktop

依 [Docker Desktop Windows 安裝指南](https://docs.docker.com/desktop/setup/install/windows-install/)檢查系統與虛擬化需求，安裝 Docker Desktop，再啟動 Linux 容器引擎。若使用 WSL 2，請先依 [Microsoft 安裝指南](https://learn.microsoft.com/zh-tw/windows/wsl/install)完成設定。確認 Docker Desktop 有足夠記憶體、CPU 與磁碟空間，再回到[準備建置機](#準備建置機)執行環境檢查。
