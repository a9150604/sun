# I²C 與 polling 自動測試

在專案根目錄執行 `sh sim/run_i2c.sh`。需要 Icarus Verilog 12 或更新版本，以及同版本的 `vvp`。腳本會在暫存目錄編譯引擎、buffer 與三種 bank 組態。每項比對失敗或超時都會觸發 `$fatal` 並回傳非零狀態。測試直接驅動 RTL 命令或主機端的 32-bit 資料埠，編譯檔案清單不含 PCIe IP。

## 測試案例

| 組態與案例 | 刺激及預期結果 |
|---|---|
| 8 埠引擎／獨立時序 | 同時發起多個 descriptor，混合不同長度、間隔、方向與回傳資料。獨立拉低其中一個埠的 SCL，確認該埠能回報 timeout，其他埠可繼續完成。 |
| 共用 RAM／雙端口 | 在同一組 8 埠並行存取，檢查影子及已公開 bank、host 與引擎同時讀寫、預讀及 stall、byte enables、前景操作時的 staging 鎖定與尾端遮罩。 |
| 引擎／最大 descriptor | 從 offset 0 讀 256 bytes，逐 byte 比對資料及接收索引。每個實體分段最多 8 bytes，各有一組寫入 offset、repeated START 與最終 NACK。模型量測相鄰 STOP 與 START 的最短間隔。 |
| 引擎／六種存取 | 分別執行單 byte 與 burst 的 indexed read、indexed write 和 current-address read。對每個成功 descriptor 檢查 START、repeated START、STOP、主端 ACK 與 NACK 數量。 |
| 引擎／選頁與邊界 | 對 126、127 寫 BankSelect／PageSelect，比對不同頁面的同一 upper offset。indexed read 跨越 127 時重新定址，current read 跨越同一邊界時沿用目標模組的指標回捲。 |
| 引擎／分段寫入 | 寫入 12 bytes。第一段完成後目標對下一個地址 NACK 一次。確認目標只接受 12 個資料 bytes，逐 byte 讀回，檢查沒有重放已接受的資料。 |
| 引擎／錯誤 | 不合法 opcode、零長度與長度 257 必須直接回報。模擬裝置不存在、第二個寫入資料 byte NACK、有限時間的 clock stretching、SCL 持續為低及地址送出時的 arbitration loss。檢查錯誤碼及解除故障後的下一次成功交易。 |
| 64 埠／同時 polling | 每個目標使用不同資料特徵，各自接到獨立的開漏 SCL/SDA。確認曾有 64 個目標同時處於有效 transaction。巡讀每個埠的 packed cache，第一個 word 等待 ready，下一個連續 word 須於下一個 clock 完成，核對資料順序及各埠 metadata。 |
| 64 埠／並行讀寫 | 在各埠暫存區寫入不同 payload，對 64 個目標發出前景寫入命令。清除暫存區，再讀回並檢查每一個對應目標的資料。 |
| 3 埠／前景排程 | 在 polling 期間送出 descriptor，再送第二個要求。檢查 outstanding、rejected 和 W1C，確認鄰埠持續更新。在 32-byte scan 的第一段中間再次插入前景命令，檢查第 8 byte 後即切換，且 generation 和已公開的範圍仍代表上一個完整 scan。 |
| 3 埠／故障中的快取 | 改變 polling 範圍，在新範圍已接收部分資料時持續拉低 SCL。檢查 timeout，核對舊 generation、範圍及資料沒有混入新一輪的 bytes。目標釋放匯流排後，等待新的完整範圍公開。 |
| 3 埠／CSR 與錯誤 | 驗證四個 byte lanes 的寫入遮罩、無效 opcode／長度、超出低頁的 polling 範圍，以及模組拔除時的失敗與重新插回後的恢復。 |
| 3 埠／全低頁與告警 | 讀 0..127，檢查尾端 selectors。目標對 8..13 實作 clear-on-read，下一次快取中對應 byte 變成零，sticky flag 仍保留上一筆事件。選擇特定位元與 byte lane 清除後重新讀回。 |
| 13-byte 快取、5-byte 前景暫存 | 重新 elaboration 時改用非 4 倍數容量。核對容量回報、超界長度拒絕、packed view、最後一個 word 的零填充，以及實際 5-byte I²C 操作。 |

## 行為模型範圍

`cmis_target.sv` 以線上的 SCL/SDA 偵測 START/STOP 並實際傳送 ACK 與資料。模型實作 7-bit 位址 0x50、lower 128 bytes、兩個 bank 的 upper page 00h/10h、128-byte 內部位址回捲以及 lower 8..13 的 clear-on-read 行為。其餘 bytes 用於可預測的測試資料及可寫 scratch。模型提供明確可重現的匯流排行為，實際模組的唯讀／保留欄位、光學監測值、狀態機與實體電氣條件仍需板上確認。

64 埠的循序讀取檢查 FPGA 應用埠完成首筆存取後，每個 clock 接受下一個連續 32-bit word 的能力。它沒有量測 PCIe 鏈路、DMA 或主機驅動程式的吞吐。
