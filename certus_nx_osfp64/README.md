# Certus-NX · PicoRV32 直接控制 64 路 OSFP I²C master

目標料號為 **LFD2NX-65-9BG484I**，工具為 **Radiant 2025.2.1**，PCIe 配置為 **PCIe x1 IP v3.0.1、Gen2 x1、DMA only**。主機 CPU 經 PCIe 將命令送進 mailbox，或由測試端經 UART 8N1 發送命令。兩個入口都由 PicoRV32 firmware 處理。Firmware 指定 master、操作、模組位址和長度，再寫入該埠的 CMD，啟動一筆實體 I²C 交易。

[整體架構圖](docs/architecture.svg) · [命令與資料流程圖](docs/command-data-flow.svg) · [命令格式圖](docs/command-formats.svg) · [逐步時序與封包範例](docs/architecture.md)

## 不接 PCIe 的第一次測試

**Radiant 2025.2.1／QuestaSim**：開啟模擬器，在 **QuestaSim Transcript** 切換到 `certus_nx_osfp64` 目錄，執行以下兩行，即可用實際 PicoRV32 韌體測試 UART、I²C 讀寫和 polling，並查看波形。

```tcl
source sim/questa/run.do
osfp_run gui soc-uart
```

[QuestaSim 使用方法、批次回歸及全部案例](sim/questa/README_zh_TW.md)

**Icarus Verilog**：安裝 Icarus Verilog 12 以上版本、GNU Make 及 Python 3，在專案根目錄執行 `make test`。兩種模擬流程都使用隨附的 `firmware/firmware.hex`。修改韌體後，可用支援 RV32I 的 bare-metal RISC-V GCC 和 binutils 執行 `make firmware`，再重跑 SoC 案例。

硬體可先使用 `osfp_uart_top`。提供符合參數的自由運行時鐘，預設 50 MHz，UART 預設 115200 8N1。板上腳位由實際原理圖決定。

例如讀取埠 7 的四個低頁監測 bytes，在 host 安裝 pyserial 後執行：

```sh
python3 host/uart.py /dev/ttyUSB0 read 7 0x0e 4
python3 host/uart.py /dev/ttyUSB0 poll 7 0x0e 12
python3 host/uart.py /dev/ttyUSB0 cache 7 0x0e 4
```

第一條命令會存取實體模組。後兩條設定背景掃描範圍並讀取已發佈的樣本。剛切換範圍時要等到新範圍完成第一次發佈。

## 控制與資料路徑

| 動作 | 誰發命令 | 資料從哪裡到哪裡 |
|---|---|---|
| PCIe 指定位址寫入 | 主機先放 payload 和 mailbox 命令。PicoRV32 輪詢 req，驗證後對指定 master 逐段寫 DESC 和 CMD | 主機記憶體 → DMA → 該埠 staging → I²C master → OSFP |
| PCIe 指定位址／current-address 讀取 | PicoRV32 對指定 master 發起各段讀取。所有段結束後，先寫 status，再寫 ack | OSFP → I²C master → staging → DMA → 主機記憶體 |
| UART 讀寫 | PicoRV32 從 RX FIFO 取出封包、驗證 CRC，使用相同的 master 暫存器 | 寫入由 PicoRV32 逐段填入 8-byte UART 暫存區；讀回由 PicoRV32 收集各段再組成 UART TX 回覆 |
| 每埠 polling | PicoRV32 依 firmware 中的起點、長度及進度逐段發 indexed read；確認整個範圍成功後，寫 META 發佈快照 | OSFP → master → 該埠未發佈的快取；發佈後可 DMA 讀取，PicoRV32 另會定時取樣 |

每次實體交易都需要一筆新的 CPU `CMD`。例如，讀完預設 128 bytes 的低頁需要 16 筆 8-byte 命令，再由 CPU 寫入一次 `META`。master 只完成已交付的交易，包括 indexed read 所需的 repeated START、ACK/NACK 和 STOP。PicoRV32 可在前一個埠尚在傳輸時，對其他埠發命令。若 CPU 暫停，已啟動的交易會完成，各埠等待下一次 CPU 授權。

- **調整 polling。** Firmware 的 `DEFAULT_POLL_START` 和 `DEFAULT_POLL_LENGTH` 決定預設範圍，執行中透過 PCIe 或 UART 的 `poll` 命令可調整單一埠。快取與 staging 的每埠實體容量由 `CACHE_BYTES`、`FG_BYTES` 決定，預設各 128 bytes。改變策略或容量內的範圍無須修改 RTL。
- **插入前景操作。** Firmware 發現某埠有前景工作時，讓該埠已授權的實體交易結束，捨棄未完成的一輪掃描，然後送出前景命令。若該埠仍啟用 polling，工作完成後從設定起點重新掃描。每個埠各有自己的進度與錯誤狀態。
- **主機快照與 CPU 監測。** DMA 可直接讀取 64 × 128 bytes 的連續已發佈快取。主機比較讀取前後的每埠 generation，只重試期間有更新的埠。PicoRV32 預設另約每秒啟動一次監測複製，把已發佈樣本讀回到 mailbox。若模組拔除或讀取失敗，原快照仍可讀，判斷新鮮度需搭配 generation 和 polling 錯誤狀態。
- **速率。** PCIe 的大批資料可直接由 DMA 搬運；低頁採樣週期還包括 PicoRV32 排程及每段實體 I²C 傳輸。不同埠、同一範圍內不同 bytes 的實際採樣時刻均可能不同。

## CMIS 存取語意

I²C 7-bit 裝置位址為 `0x50`。indexed read 先寫 offset，再用 repeated START 改成讀取；current-address read 直接傳送讀地址。支援 master ACK 中間 bytes 與 NACK 最後一個 byte、clock stretching、NACK/timeout/仲裁錯誤回報。依 CMIS 5.3 基本能力，長要求會分成最多 8-byte 的實體交易。每一筆寫入的 register 權限、原子欄位寬度與 volatile/nonvolatile 分組由呼叫端決定。多段寫入若失敗，前面成功的段可能已生效。

Polling 會移動模組內的 current-address pointer。需要延續上一筆指標時，先 pause 並等到指定埠 idle，再做 indexed/current 操作，結束後恢復原範圍。上頁存取依模組支援狀態寫入 byte 126/127 的 bank/page selector，等待切頁 hold-off 後存取 128–255。需把選頁與後續交易視為同一個埠的獨佔序列。管理軟體應保留模組規範的欄位語意，並對可能 clear-on-read 的告警另外保留事件紀錄。RTL 對 lower bytes 8–13 的 indexed 讀值提供逐位 sticky 累積。 [OIF-CMIS-05.3](https://www.oiforum.com/wp-content/uploads/OIF-CMIS-05.3.pdf)

## 位址與錯誤診斷

所有位址皆為 byte address，word 為 little-endian。PicoRV32 的程式/資料 RAM 是 16 KiB，reset vector 為 0，UART 基址為 `0x01000000`，OSFP bank 基址為 `0x02000000`，共享 mailbox 基址為 `0x03000000`。

| 相對於 OSFP bank 的位址 | 內容 |
|---|---|
| `0x00000 + 256*p` | 埠 p 已發佈快取，起始 byte 對應 META 內的 offset |
| `0x04000 + 256*p` | 埠 p 的前景寫入 payload 或讀回結果 |
| `0x08000 + 64*p` | 每埠 CSR，見下表 |
| `0x10000 + 128*p` | 預設 128-byte stride 的緊密排列快取 |
| `0x12000 + 4*p`、`0x12100 + 4*p` | 緊密排列的 generation、META 表 |

| CSR | 意義 |
|---|---|
| +0x00 POLL_CFG | 供 firmware 記錄設定及軟體讀回。bit 31 啟用、bits 16..8 長度、bits 7..0 起始 offset。單獨寫此欄位時 master 保持閒置 |
| +0x04 META | CPU 完成一輪後以完整 word 寫入 valid、長度及起始位址以發佈。讀此欄位得到目前已發佈範圍 |
| +0x08 SEQ | 每次成功發佈後增加的 32-bit generation |
| +0x0c POLL_STAT | bits 31..8 飽和失敗次數，bit 4 表示配置被拒，bits 3..0 為最近影子快取讀取錯誤 |
| +0x10 DESC | bits 31..24 是 staging／影子快取的 byte cursor，23..16 是本段長度 1–8，15..8 是模組 offset，bits 3..2 選 DMA staging、影子快取或 UART 暫存區，bits 1..0 選 indexed read／write／current read |
| +0x14 CMD | CPU 寫 bit 0 提交目前 descriptor，執行一次實體交易 |
| +0x18 FG_STAT | bit 0 未完成、bit 1 完成、bit 2 提交或發佈被拒（W1C）、bit 3 未完成的是影子快取讀取、bits 7..4 最近交易的原始錯誤 |
| +0x1c IDENT | 高 16 bits 前景資料容量，低 16 bits 快取容量 |
| +0x20、+0x24 | 已觀察到的 lower-memory flags，分別對應 bytes 8–11 及 12–13，寫 1 清除指定位元 |
| +0x28、+0x2c | UART 專用暫存區的低／高 DWORD，每 8 埠共用一組。韌體每次處理一個 UART 請求 |

I²C 原始結果 0 成功、1 後續階段 NACK、2 逾時、3 無效 descriptor、4 仲裁失敗、5 初始裝置位址 NACK。Firmware 對兩類 NACK 都回報應用層 0x11，但只有同一次分段寫入的後續段遇到初始位址 NACK 時，才會在限定時間內重送該段。UART 與 mailbox 的應用層結果另有參數、忙碌、cache 狀態與 CRC 錯誤。PCIe 的 DMA 位址使用 local offset，與 PicoRV32 的絕對位址不同。DMA 另提供 64 KiB 之內的等價位址：0x9000 為 generation 表、0x9100 為 META 表、0xA000 為 8 KiB packed cache、0xC000 為 16 KiB mailbox。完整批次和同步範例見 [host/README.md](host/README.md)。

## 專案與驗證入口

| 目錄/指令 | 內容 |
|---|---|
| `rtl/`、`third_party/` | SystemVerilog 控制器、DMA target、SoC 與 PicoRV32 核心 |
| `firmware/`、`host/` | RV32I C/啟動程式、已編譯 hex、UART client、DMA client |
| `radiant/` | PCIe 實體頂層、時脈與 reset、IP 產生及 Radiant 工程入口 |
| `make test-i2c` | pin-level CMIS model、6 種交易、64 埠、快照與故障案例 |
| `make test-soc` | 實際 PicoRV32 跑隨附 hex，驗證 UART、DMA mailbox、64 埠逐筆授權、快照發佈、定時監測及暫停 CPU 後各埠進入閒置 |
| `make test-dma`、`make test-host` | 無 IP 的 AXI master BFM 以及 Python 主機協定測試 |

本設計以參考專案 v4 的 UART RX/TX 和附 ISC 授權的 PicoRV32 寫回旁路核心為基礎。參考版使用的 PCIe bridge 範例與 4 路 I²C 暫存器架構，已改成 DMA-only 的 64 埠設計。參考來源為 commit `f498c7f44fe9d4ee8f3f69d4dd226743dc11d07b`。 [參考專案](https://github.com/a9150604/sun/tree/f498c7f44fe9d4ee8f3f69d4dd226743dc11d07b/certus_nx_picorv32_pcie_uart_dualmode_v4)

64 條 bus 各自保存時序、指標、clock-stretch timeout 和輸出控制。實作分成八組，每組每個 fabric clock 更新一條 bus 的狀態，因此八條 bus 的線上交易可重疊。每組以同步 EBR 儲存快照與前景資料。首次讀取或跳到新埠時可能多等一個 clock，同埠連續 DWORD 可在預取命中時每個 clock 完成一筆。資源估算、時脈假設、板級條件與重跑方式見下列文件。

- [Radiant 工程建立、授權 IP 產生與板級接線](radiant/README_zh_TW.md)
- [資源估算、料號容量與 Yosys 重跑指令](radiant/area.md)
- [PicoRV32 firmware、UART 封包、DMA mailbox 與 flags 操作](firmware/README.md)
- [主機 DMA 批次讀寫與一致性](host/README.md)
- [I²C 模擬案例與 CMIS 模型涵蓋範圍](sim/I2C_TESTS.md)
