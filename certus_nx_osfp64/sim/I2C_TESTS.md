# CPU 控制的 I²C 與 polling 測試

在專案根目錄執行 `sh sim/run_i2c.sh`。需要 Icarus Verilog 12 或更新版本及同版本的 `vvp`。測試腳本會在暫存目錄編譯六種測試組態，遇到比對錯誤或逾時會回傳非零狀態。執行環境只需開放 RTL 與行為模型。

bank 測試中的 MMIO bus functional model 扮演 CPU。它寫入 `DESC`，再寫一次 `CMD` 執行一次實體 I²C 存取。每次 indexed read 包含寫入 offset、repeated START、讀資料與 STOP。測試端在分段間決定何時執行前景命令、重新開始掃描、重試失敗或寫入 `META` 發布快照。`make test-soc` 則從實際 PicoRV32 執行 firmware 的入口驗證系統。

| 組態與案例 | 刺激及預期結果 |
|---|---|
| 1 埠引擎／傳輸界線 | 成功 descriptor 必須產生一筆 1..8 bytes 存取、一次 STOP。逐 byte 比對接收索引及資料，核對 START、repeated START、ACK、最終 NACK 和 STOP 至下一個 START 的最短間隔。reset、成功和錯誤完成後皆檢查閒置期。 |
| 1 埠引擎／六種存取 | 單 byte 及 burst 的 indexed read、indexed write、current-address read 比對資料與 current pointer。在 126、127 寫 bank／page，再讀不同頁面的相同 upper offset。跨越 127 的單筆讀取驗證目標模組的原生指標回捲。 |
| 1 埠引擎／分段寫入 | 測試端分兩次送出 8+4 bytes。讓目標對第二筆起始地址 NACK，確認未收到任何自行重試，顯式重送第二筆。檢查最終 payload 正確且目標只寫入 12 bytes。 |
| 1 埠引擎／錯誤 | opcode、長度 0、9 及 256 非法時不得出現 START。注入首次地址 NACK、repeated START 後的地址 NACK、資料 NACK、clock stretching、SCL 卡低及 arbitration loss。核對回報與復原後下一筆成功交易。 |
| 8 埠引擎／獨立時序 | 同時提出八個 descriptor，改變送出埠的輸入以檢查 descriptor 已鎖存。混合讀寫及長度，以不同 payload 比對。拉低一個埠的 SCL，另外七埠必須各自完成；同時檢查 400 kHz 設定下的 SCL 高低脈寬。 |
| 共用 RAM／雙端口 | 在一組 8 埠並行存取，檢查 shadow 及已發布 bank、host 與引擎同時讀寫、預讀及 stall、byte enables、staging 鎖定與尾端遮罩。 |
| 64 埠／CPU 發令 | 各埠先設定啟用 polling 的範圍，並寫 descriptor，等待後核對 64 個線上 START 計數皆為零。CPU 對各埠只發一個 8-byte 讀取命令，核對每埠 8 bytes 和 2 個 START（含 repeated START）。停頓後顯式送第二個命令，核對每埠累計 16 bytes 和 4 個 START，曾有 64 個目標同時處於有效 transaction。 |
| 64 埠／前景資料與發布 | 每埠在 cache 命令 outstanding 時寫入各自前景 staging 並讀回。檢查重複命令、執行中發布、不完整發布、錯誤起點發布的拒絕和 W1C。即使 CPU 已讀完全部分段，舊 SEQ、META 及可見資料仍維持至 CPU 寫 META 成功。在 packed cache 跨埠巡讀，每埠首個 dword 握手後的三個連續 dwords 必須逐 clock 完成。最後 64 路分別送出對應 payload 並實際從線上讀回。 |
| 3 埠／中斷、故障與復原 | CPU 插入一筆前景工作，檢查原快照仍一致。以錯誤的第二段來源與一段故意卡低的 SCL 分別製造不完整掃描，兩者皆不可發布。其他埠繼續服務。CPU 清除故障、重發完整範圍後才更新 generation。模組拔除時，在 CPU 發出下一個命令前不得自行重試。 |
| 3 埠／完整低頁及 COR | CPU 透過 16 個明確的 8-byte cache 命令收集每次完整 128-byte 低頁，再寫 META 發布。核對 selector 和 clear-on-read 行為：第二輪即時快取的 flag bytes 已清除，硬體 sticky flag 保留已觀察事件，依 byte lane 與 W1C mask 可選擇性清除。 |
| 3 埠／前景介面 | 驗證 indexed/current 六種存取、最後一個 byte 的 NACK、TX/RX 使用非零 staging offset、部分 byte lane 寫入。無效的實體長度、buffer 邊界、cache destination 與 opcode 必須回報錯誤且不觸發 START。 |
| UART scratch／DMA 並行 | CPU 使用各組共用的 8-byte scratch（+0x28／+0x2c）及 DESC bit 3 執行實體 I²C TX 和 RX。兩次命令執行中皆讀寫同一埠的 host staging，確認資料互不影響。同組不同埠的 CSR 應看到相同 scratch；64 埠組態同時核對另一組的兩個 words 不受影響。非零 cursor、同時指定 cache 與 scratch，或超過 8 bytes 必須直接回報錯誤。5-byte staging 組態仍能完成 8-byte scratch 命令。 |
| 13-byte cache、5-byte staging | CPU 以 8+5 bytes 建立快照。核對容量回報、不完整發布拒絕、packed 尾端零填充、越界範圍拒絕，以及實際 5-byte 前景傳輸。 |

## 行為模型範圍

`cmis_target.sv` 在 SCL/SDA 上偵測 START／STOP 並送出 ACK 及資料。模型支援 7-bit 位址 0x50、lower 128 bytes、兩個 bank 的 upper page 00h/10h、128-byte 內部位址回捲，以及 lower 8..13 的 clear-on-read。其他 bytes 用作測試特徵值或可寫的暫存區。實際模組的保留欄位、光學監測、狀態機與電氣條件需經板上驗證。

連續讀取的吞吐檢查點位於 FPGA 應用介面。PCIe IP、主機驅動與實際吞吐量需要另外驗證。
