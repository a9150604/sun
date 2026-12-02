# 64 埠 OSFP 管理架構與命令圖解

PicoRV32 韌體負責選埠、挑選前景或輪詢工作，並為**每筆實體 I²C 交易**寫入一組 `DESC`、`CMD`。RTL 保存 64 個 master 的交易狀態、驅動各自的 SCL/SDA，並將收到的 byte 放入指定緩衝區。Host CPU 要求讀寫實體 OSFP 時經 PicoRV32 排程。讀取已採集的 64 埠監測影像時，PCIe DMA 可直接讀 FPGA cache。

<a id="hardware"></a>

## 系統與控制權

[![64 埠硬體方塊圖，從 Host CPU 與 UART 到 64 組 I²C master](architecture.svg)](architecture.svg)

[開啟可縮放的獨立 SVG 圖檔](architecture.svg)

每個群組在一個 fabric clock 更新一個埠的狀態。八個埠各有自己的時序、狀態及 open-drain 輸出，線上交易可重疊。八個群組同時工作。PCIe 頂層讓 CPU、AXI target 與 I²C 邏輯共用連續 125 MHz，CPU 可在 PCIe 未連線時服務 UART。獨立 UART 頂層預設 50 MHz。實作與板卡時脈請見 [SoC](../rtl/osfp_soc.sv)、[I²C master](../rtl/osfp_i2c.sv) 與 [Radiant 整合說明](../radiant/README_zh_TW.md)。

<a id="pcie-command-flow"></a>

## 從 Host CPU 到實體模組

[![PCIe、UART、PicoRV32 命令及資料流程](command-data-flow.svg)](command-data-flow.svg)

以下為 indexed write。H2F 代表主機向 FPGA 傳輸，F2H 代表 FPGA 向主機傳輸。每個箭頭的 DMA 完成只代表本次記憶體搬移完成。**OSFP 命令的完成條件是新 ACK 序號匹配，且 status 為成功。**

```mermaid
sequenceDiagram
    participant H as Host CPU
    participant D as PCIe DMA 與 AXI target
    participant M as Mailbox 與 staging
    participant P as PicoRV32
    participant I as 埠 p 的 I²C master
    participant O as OSFP p
    H->>D: F2H 查 READY，確認 slot 的 req 等於 ack
    H->>D: H2F 將 payload 放進埠 p 的 staging
    D->>M: 寫入資料
    H->>D: H2F 寫參數，再單獨寫新 req
    D->>M: 更新該埠命令 slot
    P->>M: 遇到 req 與 ack 不同，讀 op、offset、len
    loop 每段 1 至 8 bytes
        P->>I: 寫 DESC，寫 CMD 啟動
        M->>I: 從 staging 的 cursor 取資料
        I->>O: 地址、register offset、資料
        O-->>I: ACK 或 NACK
        P->>I: 讀取 FG_STAT 決定繼續或結束
    end
    P->>M: 先寫 status，再寫 ack 等於 req
    H->>D: F2H 讀 slot，檢查 ack 與 status
```

Indexed read 和 current-address read 走相同的命令路徑。資料流反向，OSFP → I²C master → staging。前景讀取成功後 Host 才從 staging 進行 F2H。同一埠的 DMA 提交者從準備 staging 到取回結果之間須協調獨占。UART 使用獨立 scratch，因此 Host 可在該埠進行 UART 或 polling 交易期間預備 DMA payload。埠上的實體交易依序執行，不同埠的交易可並行。若多筆命令依賴同一模組的 current address 或 page/bank 設定，發送端仍須協調這整個序列。[主機端操作](../host/README.md)

### 同一埠的三條資料路徑

| 操作 | 資料在 FPGA 與 OSFP 之間的行進順序 | Host 可以採用資料的時間 |
|---|---|---|
| 寫實體 register | 主機 payload → H2F → staging → master TX → OSFP | 命令 ack 匹配且 status=0，表示線上資料已送達。模組內部寫入仍有其處理時間。 |
| 即時讀 register | OSFP → master RX → staging → F2H → 主機緩衝區 | 先等命令 ack 和 status，再送讀 staging 的 DMA 並等 DMA 完成。 |
| 讀背景輪詢影像 | OSFP → master RX → shadow → 成功發佈的 bank → F2H → 主機緩衝區 | Host 比對前後 SEQ 並檢查 META，有效範圍內的 bytes 可直接採用。 |

### DMA 命令格式與順序

[![PCIe mailbox、UART 封包與 PicoRV32 MMIO 命令格式](command-formats.svg)](command-formats.svg)

以下三個位址空間分別是 PCIe DMA IP 的 **BAR0 控制暫存器**、descriptor 內的 **FPGA local byte address**、PicoRV32 的 **CPU byte address**。例如主機在 BAR0 啟動 H2F，descriptor 的目的欄填 `0xC000+32*p`，CPU 從 `0x03000000+32*p` 看到同一個命令。

| 每埠物件 | Host DMA local 位址（64 KiB 別名） | PicoRV32 位址 |
|---|---|---|
| mailbox slot | `0xC000 + 32*p` | `0x03000000 + 32*p` |
| DMA foreground staging | `0x4000 + 256*p` | `0x02004000 + 256*p` |
| UART scratch（8 bytes / 群） | CPU 專用 | `0x02008028 + 64*p` 與後續一個 word，同群 8 埠互為別名 |
| 已發佈 cache | `0xA000 + 128*p` | `0x02000000 + 256*p` |
| generation、META | `0x9000 + 4*p`、`0x9100 + 4*p` | 每埠 CSR 的 +0x08、+0x04 |
| READY | `0xCFFC` | `0x03000FFC` |

```text
一個 mailbox slot，32 bytes。每欄一個 32-bit little-endian word
+00       +04       +08       +0C       +10       +14       +18 / +1C
request   ack       opcode    offset    length    status    保留
Host 送單  FW 完成   Host      Host      Host      FW 結果
```

Host 確認 READY 等於 `0x4F534631`，且舊 req 等於舊 ack。它先以對齊的 slot 起點寫前 20 bytes（舊 req、舊 ack、op、offset、length），再以同一個起點寫入新 req 的 4 bytes。前一筆 DMA 資料可見後再開始下一筆。比較序號使用 32-bit 相等，支援迴繞。硬體 DMA descriptor 的來源、目的及 descriptor 指標均對齊 32 bytes，傳輸長度為 4 bytes 的倍數；例如讀 READY 由 `0xCFE0` 搬入 32 bytes，再擷取末 4 bytes。[可執行的 Host 範例及 descriptor 格式](../host/dma_demo.py) · [Host 驅動邊界](../host/README.md)

<a id="uart-command-flow"></a>

## 從 UART 到實體模組

```mermaid
sequenceDiagram
    participant T as UART 測試電腦
    participant U as RX FIFO 與 TX
    participant P as PicoRV32
    participant L as UART scratch（每群 8 bytes）
    participant I as 埠 p 的 I²C master
    T->>U: A5 請求框
    P->>U: 讀取 UART 狀態與 DATA
    P->>P: 驗證 CRC、埠號、操作與長度
    alt 實體 write
        loop 每段 1 至 8 bytes
            P->>L: serial.data 的下一段寫入 scratch
            P->>I: DESC.bit3=1、cursor=0、CMD=1
            L->>I: master 取出 TX bytes
            I-->>P: FG_STAT 完成或錯誤
        end
    else 實體 read 或 current read
        loop 每段 1 至 8 bytes
            P->>I: DESC.bit3=1、cursor=0、CMD=1
            I->>L: 寫入 RX bytes
            I-->>P: FG_STAT 完成或錯誤
            P->>L: 讀取後附加到 serial.data 的邏輯 cursor
        end
    else 設定、快取或旗標操作
        P->>P: 更新排程或讀取 FPGA 中的資料
    end
    P->>U: 寫入 5A 回覆框
    U-->>T: status、長度、資料與 CRC
```

```text
UART request（依傳送順序，欄位各一個 byte）
[A5] [opcode] [port] [offset] [length] [payload，僅 op 1、7] [CRC-8]
     └────────────────────────── CRC 計算範圍 ────────────┘

UART response
[5A] [status] [回傳 byte 數 N] [data 0 ... data N-1] [CRC-8]
     └──────────────── CRC 計算範圍 ───────────────┘
```

UART 採全系統一次一個請求，韌體在每段完成後才重用 scratch。op 6/7 在 CPU 的 serial.data 與 sticky CSR 間搬移內容。op 0/1/2 才使用 scratch 進行實體讀寫。

每個 UART byte 使用 8N1、資料位元 LSB 先送。CRC 依 **byte 順序**採 CRC-8，多項式 `0x07`、初值 0、MSB-first、無反射、xorout 0。Host 收到整框回覆才送下一筆。錯誤回覆的 N 為 0。[韌體封包解析](../firmware/main.c) · [UART client](../host/uart.py)

| opcode | 工作 | offset、length、回傳 |
|---|---|---|
| 0 | indexed read | register offset；長度 1–128，成功回傳資料 |
| 1 | indexed write | register offset；長度 1–128，送出相同長度的 payload |
| 2 | current-address read | offset=0；成功回傳長度 1–128 的資料 |
| 3、4 | 設定 polling、暫停 polling | op 3 指定下頁起點與長度；op 4 的兩欄均為 0 |
| 5 | UART 讀已發佈 cache | 指定下頁實際位址與長度；Host DMA 可直接讀 cache |
| 6、7 | 讀取、清除 FPGA sticky flags | 限 CMIS bytes 8–13；op 7 送出要清除的 bit mask |

<a id="master-mmio"></a>

## PicoRV32 寫給每個 master 的命令

PicoRV32 的 native memory bus 以 `mem_addr` 指定位址，寫入時以 `mem_wstrb` 選擇 byte lane，讀回值在 `mem_valid && mem_ready` 的有效時脈邊緣取樣。下列地址以 `CSR(p) = 0x02008000 + 64*p` 為基底。UART、mailbox 和 master 的操作碼屬於不同介面。master 的 `op` 只有 indexed read、indexed write、current read 三種交易。

```text
DESC (+0x10)，一個 32-bit word，描述一筆線上交易
31           24 23           16 15            8 7    4 3       2       1  0
+--------------+---------------+---------------+------+-------+-------+----+
| buffer cursor| byte count    | CMIS offset   | 保留 | local | cache | op |
+--------------+---------------+---------------+------+-------+-------+----+
    bytes             1..8           0..255            scratch  shadow  0/1/2
bits[3:2] = 00 → DMA staging，01 → shadow，10 → UART scratch，11 無效。

CMD (+0x14)     寫 1，提交上面的 DESC 給這個埠
FG_STAT (+0x18) [7:4] error，bit3=正在收進 shadow，bit2=reject (W1C)
                bit1=done，bit0=busy，busy 期間不接受第二筆 CMD

POLL_CFG (+0x00) 與 META (+0x04) 共用的範圍格式
31          30                 17 16            8 7                   0
+------------+-------------------+---------------+--------------------+
| enable/V   |       保留        | length        | start              |
+------------+-------------------+---------------+--------------------+
POLL_CFG 記錄設定。韌體以 META.V=1 發佈完整影像，SEQ (+0x08) 隨成功發佈遞增。
```

三個容易混用的位置各有獨立作用。

- **CMIS offset** 是送到 OSFP 的 indexed register 位址。前景 indexed read/write 的每一段由 firmware 推進此位址。
- **buffer cursor** 是本次資料在 staging 或 shadow 中的起始 byte。資料位置為 `cursor + 此段的 byte index`。例如 12-byte 要求用兩筆交易，使用 staging 或 shadow 時，第一筆 cursor=0、長度 8，第二筆 cursor=8、長度 4。UART scratch 只有 8 bytes，每筆實體交易的 DESC 都使用 cursor=0。韌體在自己的 serial.data 依邏輯 cursor 組合或拆分資料。
- **模組 current address pointer** 由 OSFP 保存。current read 直接對器件送出讀地址，不送 register offset。若要保留上次交易留下的 pointer，先暫停該埠 polling，等該埠的交易結束，再送 indexed/current 操作。完成後恢復其 polling。

實體位址為 7-bit `0x50`，送在線上的 write/read 地址 byte 為 `0xA0` / `0xA1`。下圖每一列是一段 1–8 byte 的交易，ACK 時序、SCL stretching 與 STOP 後間隔由 RTL 處理。[Master RTL](../rtl/osfp_i2c.sv)

```text
indexed write    S  A0  ACK  offset  ACK  D0 ACK ... Dn ACK  P
indexed read     S  A0  ACK  offset  ACK  Sr  A1 ACK  D0 ACK ... Dn NACK  P
current read     S  A1  ACK                D0 ACK ... Dn NACK  P
S=START，Sr=repeated START，P=STOP；單 byte read 直接對 D0 送 NACK。
```

<a id="poll-publication"></a>

## 從輪詢到 CPU、Host 可讀的資料

```mermaid
flowchart TD
    S["PicoRV32 服務埠 p"] --> Q{"有待執行的命令？"}
    Q -->|"有"| F["等該埠在途交易完成，處理前景工作"]
    F --> S
    Q -->|"無，且 polling 啟用"| D["FW 發出一筆 indexed read<br/>DESC 指到 shadow 的 cursor，CMD=1"]
    D --> R["OSFP 返回資料，RTL 寫 shadow"]
    R --> X{"該段成功？"}
    X -->|"失敗"| E["保留已發佈 bank 與 SEQ"]
    E --> S
    X -->|"成功，還有資料"| N["FW 更新 cursor，檢查前景工作與設定"]
    N --> S
    X -->|"最後一段成功"| M["FW 寫 META，RTL 核對連續擷取範圍"]
    M --> V["切換已發佈 bank，SEQ 加一"]
    V --> H["Host 直接 DMA 已發佈的 cache"]
    V --> P["PicoRV32 定期讀取 cache，寫入 mailbox 監測副本"]
    V --> S
```

發佈要求整個 32-bit word 寫入 META，須無在途命令、shadow 已成功收齊自 cursor 0 起的連續資料，且長度、起點及 bank 版本都匹配。失敗的發佈設定 reject，Host 仍能讀到上次成功發佈的 bank。

遞增的 cursor 代表這個埠在本輪掃描累積了多少 byte。中途有前景操作、範圍變更或交易失敗時，下一輪從起點重新建構 shadow。已發佈的 bank 在下一次成功發佈前仍可讀取；查詢 `SEQ` 進展與 `POLL_STAT` 可區分新樣本與先前成功的樣本。已觀測到的低頁旗標 8–13 在 FPGA 另行以 OR 累積，可用 op 6 讀取並以 op 7 的 W1C mask 清除。[Cache 與 master 控制](../rtl/osfp_bank.sv) · [緩衝 RAM](../rtl/osfp_buffers.sv)

| 讀者 | 取得一致樣本的方式 |
|---|---|
| Host 讀最新硬體影像 | 依序讀各埠 SEQ、8 KiB cache、各埠 META、再次讀 SEQ。每埠要求 META 有效且前後 SEQ 相等，變動的埠單獨重試。64 埠的採樣時間各自獨立。 |
| PicoRV32 執行 `monitor()` | 預設每秒啟動一輪，分次複製已發佈的 words，重新檢查 SEQ 與 META，通過後將資料與來源狀態發佈到 mailbox。 |
| Host 讀 CPU 的定時監測副本 | DMA 別名下，版本欄在 `0xC800+16*p`，資料在 `0xD000+128*p`。先讀偶數版本，再讀 META、來源 SEQ、狀態與資料，最後確認相同偶數版本。奇數表示 CPU 正在寫。 |

<a id="examples"></a>

## 對照範例

**UART burst read。** SoC 測試從 port 0 讀模擬模組的 `0x42..0x44`，比對實際 TX/RX 線、回傳資料與 CRC。此範例的 `42 43 44` 是測試模組資料，實板內容由 OSFP 決定。[SoC testbench](../sim/tb_osfp_soc.sv)

```text
UART RX        A5 00 00 42 03 78
                   |  |  |  |  └── CRC(00 00 42 03)
                   |  |  |  └───── 3 bytes
                   |  |  └──────── register 0x42
                   |  └─────────── port 0
                   └────────────── indexed read

CPU MMIO       [0x02008010] ← 0x00034208  (cursor=0, len=3, offset=0x42, UART scratch)
               [0x02008014] ← 0x00000001
I²C payload    42 43 44 → scratch[0..2] → serial.data[0..2]
UART TX        5A 00 03 42 43 44 D5
                  OK  3            CRC(00 03 42 43 44)
```

**同一個 firmware 的 DMA write/read。** SoC 測試令 port 0 的 staging 保存 `AA BB CC`，送 mailbox op=1、offset=`0x60`、length=3、req=1，待 ack=1、status=0。再送 op=0、req=2，待 ack=2，staging 低 24 bits 為 `0xCCBBAA`。測試同時要求模擬 OSFP 只收到三個 write bytes。經實際 DMA 提交時使用前述對齊的 20-byte 參數加獨立 4-byte req 流程。FPGA staging 的對齊填充 byte 不會上 I²C 線。[SoC testbench](../sim/tb_osfp_soc.sv) · [DMA Host 程式](../host/dma_demo.py)

**變更掃描範圍時的控制值。** 以 port 3 掃描 `0x0E..0x19` 為例，每份樣本 12 bytes。以下數值由上方欄位直接組成。

| 時點 | PicoRV32 的 MMIO 寫入 |
|---|---|
| 設定範圍 | `[0x020080C0] = 0x80000C0E` |
| 首段 8 bytes | `[0x020080D0] = 0x00080E04`，再對 `0x020080D4` 寫 1 |
| 次段 4 bytes | 首段完成後，`[0x020080D0] = 0x08041604`，再對 `0x020080D4` 寫 1 |
| 發佈 | 兩段成功後，`[0x020080C4] = 0x80000C0E`。Host 資料從 `0xA180` 開始，首 byte 對應模組 `0x0E`。 |
