# PicoRV32 韌體及操作協定

重置後 PicoRV32 從位址 0 啟動，清除 BSS、命令信箱與監測狀態，從各埠 IDENT 讀取硬體容量，設定預設範圍並開始逐埠排程低頁掃描。設計預設每埠掃描 0–127。UART 和 DMA 都可以在運行中更改起始位址與長度。

## 建置與修改

在專案根目錄執行 `make -C firmware`。需要 Python 3、GNU Make 與含 RV32I 的 GNU RISC-V 裸機工具鏈，可透過 `CROSS` 指定工具路徑與前綴。編譯器產生 RV32I 整數指令及讀取 cycle counter 的指令，PicoRV32 須啟用 ENABLE_COUNTERS。連結腳本配置 16 KiB 指令／資料共用 RAM，預留至少 1 KiB 堆疊。專案已包含可直接模擬的 firmware.hex，每列為一個小端序 32 位 RAM word 的十六進位值。

在 main.c 修改 DEFAULT_POLL_START、DEFAULT_POLL_LENGTH、前景優先順序、每段長度或 monitor() 的取樣週期，重建映像即可沿用原 RTL。實體段長上限為 8。開機時韌體依各埠已配置容量縮短掃描長度。若自訂預設起點超出實體上限，改由位址 0 開始。位元流內的 RAM 若以 firmware.hex 初始化，實板需更新 RAM 初始化內容或重新產生位元流。硬體容量編入位元流，範圍在此容量內可由軟體動態調整。

## 操作與一致性

| opcode | 用途 | offset、length |
|---|---|---|
| 0 | 指定位址讀取 | 模組位址，1–128 bytes |
| 1 | 指定位址寫入 | 模組位址，1–128 bytes |
| 2 | current address read | offset=0，1–128 bytes |
| 3 | 開啟／修改 polling | 下頁起始位址與長度 |
| 4 | 暫停並等待 polling 釋放匯流排 | 兩欄皆 0 |
| 5 | UART 讀 FPGA 已發佈的 cache | 絕對下頁位址與長度 |
| 6 | 讀 FPGA 累積的 sticky flags | 起點 8–13，終點須在 13 以內 |
| 7 | 以 W1C 遮罩清除 FPGA 累積的 flags | 與 6 相同，資料各 bit 為 1 時清除 |

長度 1 即單 byte，較長即 burst。各埠可用容量依實際硬體參數而定。韌體的 indexed 操作限制在同一個 128-byte memory window。韌體將較長命令拆成最多 8 bytes 的實體交易。每段均由 PicoRV32 寫入新的 descriptor 和啟動命令；該埠前景交易完成前，韌體保留完整命令的下一段位址與 staging cursor。current read 使用模組當時的位址指標，受模組的頁內迴捲規則約束。要串接有相依性的交易，例如 read 後接 current read，先以 opcode 4 停止該埠的背景讀取，完成整個序列後以 opcode 3 恢復。其餘埠繼續運作。

上頁先依模組支援能力設定下頁 bank/page 選擇欄位 (126/127)，等待模組接受新的存取，再操作 128–255。設定期間同一埠應由單一控制端持有。寫入後的完成狀態表示匯流排交易結束，模組可能仍忙於內部寫入。CMIS 表 10-4 定義揮發性寫入及換頁最長 10 ms、非揮發性寫入最長 80 ms。同一邏輯寫入的續段若在第一個裝置位址 byte 收到 NACK，韌體會在先前成功寫入的 80 ms 時限內重試該續段，其他埠繼續運作。目標已準備好時可直接進入下一段；資料階段 NACK 或獨立新命令的首次 NACK 皆回報錯誤。逾時或寫入一部分才收到錯誤時，應先確認模組狀態再決定是否重送。同一埠的 DMA 命令及 staging 由一個 DMA 請求者持有直到取得結果。UART 使用獨立的暫存區，DMA 可預填相同埠的寫入資料或取回上一筆結果。PicoRV32 在每埠同時保有一項邏輯前景命令；UART 遇到正在執行的 DMA 命令可收到 BUSY，DMA 請求若在 UART 命令期間送達，會保留在信箱等待服務。需要維持模組位址指標或 bank/page 的跨命令序列，仍應由呼叫端協調同埠實體存取。

韌體每秒讀取 FPGA 快取一次並寫入主機可見的監測鏡像。各埠以 SEQ 驗證複本來自同一次發佈。若連續 3 次複製時都有新發佈，保留先前的完整樣本，並繼續服務下一埠。不同埠的樣本時間可以不同。模組失聯時，仍可看到最後一次有效資料，建議同時檢查 SEQ 的進展及 POLL_STAT 的最近錯誤和失敗計數。對 clear-on-read 欄位的背景讀取會影響實體模組的事件狀態，硬體另於各埠 CSR +0x20、+0x24 累積低頁 8–13 已觀察到的位元，以 W1C 清除。opcode 6、7 直接操作 FPGA 內已觀察到的位元。這兩個命令不會觸發 I²C，亦不改變模組的 current address。兩組 32 位元 CSR 分別取樣，若有新事件，讀兩組時的時間點可能不同。清除 masks 與新收集事件同拍時，新事件保留。

## 每筆交易如何由韌體發起

每埠保有一份工作狀態，記錄使用者命令、已完成的 byte 數、polling 範圍、未發佈的掃描進度與進行中的實體交易。主迴圈每次處理 UART、一個埠的命令／完成狀態，以及監測鏡像的一個步驟，接著處理下一埠。不同埠的實體交易可以重疊。UART 全域一次處理一個 frame，每個 8 埠群組內備有供該 frame 使用的 8-byte scratch，與主機各埠 staging 獨立。

| 階段 | PicoRV32 的動作 | RTL 的動作 |
|---|---|---|
| 背景讀取 | 確認 polling 已開啟、沒有待處理的前景命令，決定 offset、shadow cursor、段長 | 接到 CMD 後執行一個 indexed I²C read，將收到的 bytes 寫入該埠未發佈的快取 |
| 收到前景命令 | 在本段完成後捨棄未完成掃描，優先發出前景 descriptor；其後每段依前一段結果決定 | 依每個獨立 CMD 執行一次交易；PCIe payload 經該埠 staging，UART payload 經群組的專用 scratch |
| 掃描完成 | 確認整個設定範圍都成功後，單筆寫入 META 提交該埠快照 | 檢查已填寫的範圍，原子切換該埠快取 bank、更新 META 並遞增 SEQ |
| 掃描失敗或設定改變 | 放棄這次未完成的 shadow，若 polling 啟用則從新範圍的 cursor 0 重掃 | 保留先前已發佈的快取及 SEQ |

在 CPU 位址 `0x02008000 + p×0x40` 的每埠 CSR 內，+0 是設定鏡像，+4 是 META，+8 是 SEQ，+0x0C 是 polling 錯誤與計數。每一段先寫 +0x10 descriptor，再寫 +0x14 的 bit0 啟動一次。descriptor 的 bits 31–24 指定本地 buffer cursor、bits 23–16 指定段長、bits 15–8 指定 CMIS offset、bit3 指定 UART scratch、bit2 指定 polling shadow、bits 1–0 指定 indexed read、indexed write 或 current read。兩個路徑選擇位元皆為 0 時使用主機的 staging。UART 選取 scratch 時段內 cursor 固定 0，韌體在每段前後透過 +0x28、+0x2C 搬移資料，依邏輯命令的累積位移組裝完整回覆。UART 讀寫 sticky flags 直接操作 CSR。韌體讀 +0x18 取得 busy、done、rejected 與錯誤碼。錯誤 5 專指初始裝置位址 NACK，韌體依交易階段決定是否重試，對主機維持一致的 NACK 狀態碼 0x11。

每個 SCL/SDA 主控器可在其他埠收發時獨立完成已授權的實體交易。相鄰兩段之間的空檔由 CPU 的主迴圈、同時活動的埠數及 I²C 速率決定。主機批次 DMA 讀取已發佈快照可避開這段排程延遲；此時 PCIe 負載直接經快取讀出。

## UART

預設 115200、8N1。每次送出完整 request 後等到完整 response，再發下一筆。若 partial frame 的收件間隔達半秒，韌體捨棄該 frame。CRC-8 多項式 0x07、初值 0、最高位先行、無 final XOR，計算範圍從 sync 的下一 byte 到資料結尾。

| 方向 | Bytes，從左到右 |
|---|---|
| Request | A5，opcode，port，offset，length，資料（opcode 1 或 7），CRC |
| Response | 5A，status，回傳長度，資料（成功的 0、2、5、6），CRC |

status 0 成功、1 參數錯誤、2 埠忙或快取複製持續衝突、3 尚無涵蓋此範圍的快取、4 request CRC 錯誤。I²C 結果 0x11 為 NACK、0x12 timeout、0x13 invalid、0x14 arbitration lost。發生錯誤時回傳資料長度為 0。

安裝 pyserial 後，在專案根目錄可依序暫停埠 3、從指定位置讀 1 byte、從目前指標再讀 4 bytes、恢復全低頁掃描並讀快取及累積旗標。cache 指令若發生在首份完整掃描完成前，會收到狀態 3。

```sh
python3 host/uart.py /dev/ttyUSB0 pause 3
python3 host/uart.py /dev/ttyUSB0 read 3 0x10 1
python3 host/uart.py /dev/ttyUSB0 current 3 4
python3 host/uart.py /dev/ttyUSB0 poll 3 0 128
python3 host/uart.py /dev/ttyUSB0 cache 3 0x10 8
python3 host/uart.py /dev/ttyUSB0 flags 3 8 6
python3 host/uart.py /dev/ttyUSB0 clear-flags 3 8 01
```

寫入用法為 `python3 host/uart.py DEVICE write PORT OFFSET HEXDATA`。依模組文件選擇允許寫入的位址、長度及資料，工具會依十六進位資料長度決定交易長度。

## DMA 信箱

CPU 位址 0x03000000、PCIe 主機位址 0xC000（亦可用 0x100000）對應同一份 16 KiB 信箱。以下為相對於信箱起點的 **byte offset**。控制欄位一律為小端序 32 位元。主機等待 +0xFFC 讀到 0x4F534631 後才提交命令。重置後先前尚未完成的 request 應視為結果未知。

| 信箱位移 | 用途 |
|---|---|
| p×32 +0／+4 | request sequence／completion sequence |
| p×32 +8／+12／+16 | opcode／offset／length |
| p×32 +20 | status |
| 0x0800+p×16 +0／+4／+8／+12 | 監測鏡像的版本計數／META／資料來源 SEQ／POLL_STAT |
| 0x1000+p×128 | 該埠 CPU 最近定時讀取的資料，低位址對應 META 所述的起點 |

每埠可同時持有一份命令，64 埠可並行。當 req==ack 時，把寫入資料先放進主機位址 0x04000+p×256，填妥 opcode、offset、length，依序完成 DMA 傳輸後最後更新 req。主機必須等待 ack 等於新序號後才讀 status 及結果。讀命令資料同樣在 0x04000+p×256。序號可遞增並以 32 位元迴捲。主機驅動應確保 DMA 完成及記憶體可見性，再越過這些發佈邊界。逾時後不得提前覆寫仍待處理的 slot/staging。

監測鏡像資料用版本計數進行一致性檢查。先讀偶數版本、META 及有效長度的資料，再讀版本，兩次相同且為偶數才接受。META 的 bit31 表示有效，bits 16:8 為長度，bits 7:0 為起點；複製在進行中時版本為奇數。欲讀取 FPGA 最新一次完整掃描，可使用主機的連續 8 KiB cache 視窗與各埠 SEQ 比對，避開 CPU 定時取樣延遲。詳見 host/dma_demo.py。
