# Certus-NX · PicoRV32 · 64 埠 OSFP 管理控制器

目標料號為 **LFD2NX-65-9BG484I**，工具為 **Radiant 2025.2.1**，PCIe 配置為 **PCIe x1 IP v3.0.1、Gen2 x1、DMA only**。同一份 firmware 可用 UART 8N1 或主機 DMA mailbox 控制各埠。下載本目錄後，在目錄根層執行下列命令。

## 不接 PCIe 的第一次測試

1. 安裝 Icarus Verilog 12 或更新版本、GNU Make 及 Python 3。
2. 執行 `make test`。測試直接載入隨附的 `firmware/firmware.hex`。
3. 要修改 firmware，安裝支援 RV32I 的 bare-metal RISC-V GCC、binutils，執行 `make firmware`，再執行 `make test-soc`。
4. 在硬體上可先使用 `osfp_uart_top`。提供符合參數的自由運行時鐘，預設 50 MHz，UART 預設 115200 8N1。板上腳位由實際原理圖決定。

例如讀取埠 7 的四個低頁監測 bytes，在 host 安裝 pyserial 後執行：

```sh
python3 host/uart.py /dev/ttyUSB0 read 7 0x0e 4
python3 host/uart.py /dev/ttyUSB0 poll 7 0x0e 12
python3 host/uart.py /dev/ttyUSB0 cache 7 0x0e 4
```

第一條命令會存取實體模組。後兩條設定背景掃描範圍並讀取已發佈的樣本。剛切換範圍時要等到新範圍完成第一次發佈。

## 資料流與控制權

```text
Host DMA ↔ PCIe x1 DMA AXI master ↔ AXI4 burst target ─┬─ 快取/狀態 → Host
                                                     ├─ 每埠 foreground 資料區
                                                     └─ mailbox ↔ PicoRV32
UART RX/TX ↔ FIFO / MMIO ↔ PicoRV32 ── 每埠 descriptor、poll 設定
                                   └─ 週期讀回 → CPU 監測副本

64 個排程上下文 → 64 對 open-drain SCL/SDA → OSFP 0 … 63
各埠接收資料 → 寫入背景快照 → 完整成功才切換已發佈版本
```

- **Polling**　firmware 開機後依每埠容量啟用 lower memory 掃描，預設為 byte 0–127。埠號、起始位址和長度可在執行中調整。`CACHE_BYTES` 和 `FG_BYTES` 決定每埠硬體容量；一般配置為 128。修改掃描範圍無須重新合成。修改實體儲存容量需要重新實作 FPGA。
- **Foreground**　單 byte 與 burst 共用「操作＋長度」descriptor。支援 indexed read、indexed write 和 current-address read。對指定埠的前景操作在 I²C 交易邊界取得優先權，其他埠繼續工作。中斷或失敗的掃描不會覆寫上一份完整資料。完成前景操作後，自動回到該埠設定的 polling 範圍。
- **Firmware**　PicoRV32 定期從硬體快取讀取監測值，開機預設約每秒啟動一次掃描。並行主機命令使用 64 個 mailbox slot，寫入 payload、descriptor 後才送 sequence，firmware 完成後最後更新 ack。監測指標與副本另有版本欄位。主機可直接 DMA 讀硬體快取，也可讀 CPU 處理後的副本。
- **吞吐量**　連續 cache aperture 將 64 × 128 bytes 排成 8 KiB。讀取範例會核對每埠 generation，僅重試在搬移中更新的埠。I²C 掃描在背景並行，PCIe 傳輸已採集的快照時不需再等待 I²C。寫入大量模組時，可先 DMA 填入多埠 staging 再並行送命令。各模組在匯流排上的可寫入速率仍受 SCL 與模組寫入處理時間限制。
- **一致性**　一個成功 generation 代表該埠完整掃描過一次；不同 bytes 的實體採樣時間分布在該次 I²C 掃描期間。跨模組也各有自己的時間點。拔除模組後會保留最後有效的資料，判讀時應搭配 generation 增量、錯誤碼與累計錯誤數。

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
| +0x00 | 設定值，bit 31 啟用；bits 16..8 長度；bits 7..0 起始 offset |
| +0x04、+0x08 | 已發佈 META（bit 31 有效，範圍格式同上）、32-bit generation |
| +0x0c | bits 31..8 飽和失敗計數，bit 4 配置被拒，bits 3..0 最近 polling 錯誤 |
| +0x10、+0x14 | DESC 的 bits 24..16 長度、15..8 offset、1..0 操作；寫 CMD bit 0 送出 |
| +0x18 | bit 0 有未完成工作，bit 1 完成，bit 2 拒絕重複請求（W1C），bit 3 polling 中；bits 7..4 前景錯誤 |
| +0x1c | 高 16 bits 為前景資料容量，低 16 bits 為快取容量 |
| +0x20、+0x24 | 已觀察到的 lower-memory flags，分別對應 bytes 8–11 及 12–13，寫 1 清除指定位元 |

I²C error 0 成功、1 NACK、2 逾時、3 無效 descriptor、4 仲裁失敗。UART 與 mailbox 的應用層結果另有參數、忙碌、cache 狀態與 CRC 錯誤。PCIe 的 DMA 位址使用 local offset，與 PicoRV32 的絕對位址不同。DMA 另提供 64 KiB 之內的等價位址：0x9000 為 generation 表、0x9100 為 META 表、0xA000 為 8 KiB packed cache、0xC000 為 16 KiB mailbox。完整批次和同步範例見 [host/README.md](host/README.md)。

## 專案與驗證入口

| 目錄/指令 | 內容 |
|---|---|
| `rtl/`、`third_party/` | SystemVerilog 控制器、DMA target、SoC 與 PicoRV32 核心 |
| `firmware/`、`host/` | RV32I C/啟動程式、已編譯 hex、UART client、DMA client |
| `radiant/` | PCIe 實體頂層、時脈與 reset、IP 產生及 Radiant 工程入口 |
| `make test-i2c` | pin-level CMIS model、6 種交易、64 埠、快照與故障案例 |
| `make test-soc` | 實際 PicoRV32 跑隨附 hex，UART、mailbox、定時監測、跨埠命令 |
| `make test-dma`、`make test-host` | 無 IP 的 AXI master BFM 以及 Python 主機協定測試 |

本設計以參考專案 v4 的 UART RX/TX 和附 ISC 授權的 PicoRV32 寫回旁路核心為基礎。參考版使用的 PCIe bridge 範例與 4 路 I²C 暫存器架構，已改成 DMA-only 的 64 埠設計。參考來源為 commit `f498c7f44fe9d4ee8f3f69d4dd226743dc11d07b`。 [參考專案](https://github.com/a9150604/sun/tree/f498c7f44fe9d4ee8f3f69d4dd226743dc11d07b/certus_nx_picorv32_pcie_uart_dualmode_v4)

64 條 bus 各自保存時序、指標、clock-stretch timeout 和輸出控制。實作分成八組，每組每個 fabric clock 更新一條 bus 的狀態，因此八條 bus 的線上交易可重疊。每組以同步 EBR 儲存快照與前景資料。首次讀取或跳到新埠時可能多等一個 clock，同埠連續 DWORD 可在預取命中時每個 clock 完成一筆。資源估算、時脈假設、板級條件與重跑方式見下列文件。

- [Radiant 工程建立、授權 IP 產生與板級接線](radiant/README_zh_TW.md)
- [資源估算、料號容量與 Yosys 重跑指令](radiant/area.md)
- [PicoRV32 firmware、UART 封包、DMA mailbox 與 flags 操作](firmware/README.md)
- [主機 DMA 批次讀寫與一致性](host/README.md)
- [I²C 模擬案例與 CMIS 模型涵蓋範圍](sim/I2C_TESTS.md)
