# 主機端存取

讀取 64 個模組的監測資料時，DMA 可直接搬移 FPGA 的 polling cache。PicoRV32 firmware 管理各埠的 polling 範圍與執行進度，向 I²C 硬體下達每段傳輸命令，並在整段資料成功收齊後發佈該埠的新 cache generation。UART 與 PCIe mailbox 的前景讀寫命令都由 firmware 處理。cache 和 foreground staging 都是小端序。以下是 **DMA descriptor 的 FPGA local byte address**，系統記憶體端的 DMA 位址由作業系統驅動程式配置。

| FPGA local address | 大小 | 用途 |
| --- | --- | --- |
| `0x04000 + port*256` | 每埠最多 128 bytes | 單次命令的寫入資料或讀出結果，容量見該埠 IDENT |
| `0x08000 + port*64` | 每埠 64 bytes | DMA 可讀取控制與狀態。此區的命令、旗標清除與 cache 發佈由 PicoRV32 寫入 |
| `0xa000 + port*128` | 每埠 128 bytes | 最新成功發佈的 polling 資料，byte 0 對應 META.start |
| `0x9000 + port*4` | 每埠 4 bytes | 成功發佈一次後遞增的 generation，u32 |
| `0x9100 + port*4` | 每埠 4 bytes | META 的 bit 31 表示有效，bits 16..8 是長度，bits 7..0 是 CMIS 起始位址 |
| `0xc000 + port*32` | 每埠 32 bytes | firmware mailbox slot |
| `0xcffc` | 4 bytes | firmware 就緒標記 `0x4f534631` |

`dma_demo.py` 預設使用上表 64 KiB local aperture 內的位址。DMA target 也接受完整位址：cache `0x10000`、sequence `0x12000`、metadata `0x12100` 與 mailbox `0x100000`。這兩套位址對應相同的實體資料。

## 在主機實作 transport

`dma_demo.py` 以 Python 3.9+ 和標準函式庫執行。使用既有驅動的應用程式可直接建立 `Client(transport)`。命令列接受 `--adapter module:factory`，其中 factory 是回傳下列物件的無參數函式。實際的 Lattice 驅動、描述子配置、系統實體頁面映射與完成通知由板卡使用的驅動介面決定。

- `read(local_address, length) -> bytes` 將指定數量的 bytes 從 FPGA 搬到主機，等待完成後回傳。如有錯誤，拋出例外。
- `write(local_address, data) -> None` 將 bytes 從主機搬到 FPGA，於後續命令可觀察到寫入時才回傳。實作須完成平台要求的 posted-write flush、記憶體屏障、非一致性快取同步與 DMA completion 檢查。
- 依 PCIe x1 IP User Guide 的 descriptor 規格，local descriptor 基址按 32 bytes 對齊，傳輸長度是 4 的倍數。讀取局部 metadata 時，以對齊的 descriptor 搬回必要的前綴，再擷取需要的欄位。範例將讀取分成最多 256 beats 且不跨 4 KiB 的區塊；若 adapter 和 DMA 硬體接受至少 8 KiB 的連續 descriptor 並分割成合法 AXI INCR，在 transport 設定 `supports_large_descriptors = True`。這樣每次 64 埠快照只提交四次讀取（256、8192、256、256 bytes），並維持原有的 generation 比對順序。對同一 endpoint 的操作及其內部讀取以遞增地址順序完成。 [Lattice PCIe x1 IP User Guide，DMA descriptors](https://www.latticesemi.com/api/document/download?id=52467)

下例的 `board_dma` 代表使用者平台提供的 adapter 模組。write 命令的 offset 和資料應依實際模組的可寫欄位選擇。

```sh
python3 host/dma_demo.py --adapter board_dma:open_endpoint snapshot
python3 host/dma_demo.py --adapter board_dma:open_endpoint poll 3 0x0e 12
python3 host/dma_demo.py --adapter board_dma:open_endpoint read 3 0x0e 2
python3 host/dma_demo.py --adapter board_dma:open_endpoint pause 3
python3 host/dma_demo.py --adapter board_dma:open_endpoint read 3 0x10 1
python3 host/dma_demo.py --adapter board_dma:open_endpoint current 3 2
python3 host/dma_demo.py --adapter board_dma:open_endpoint poll 3 0 128
python3 host/dma_demo.py --adapter board_dma:open_endpoint flags 3 8 6
python3 host/dma_demo.py --help
```

## 一致性與吞吐量

`Client.snapshot()` 依序搬移 generation 表、cache、META 表及第二份 generation 表。只有 META 有效且前後 generation 相等，才接受該埠資料。其餘埠按連續區間重試，超過上限會列出未能取得樣本的埠。這提供每一埠個別一致的資料，多埠發佈時間可以不同。poll 命令成功表示 firmware 已接受新的範圍。要確認收到新範圍的第一筆資料，可在下命令前記下目標埠的 generation，然後讀到新的 generation，並核對 start 與資料長度。若有缺席的模組，呼叫 `snapshot(ports=[...])` 選擇要監測的埠。前後兩次讀取間隔應短於 generation 完整迴繞的時間。裝置重設後須重新開始讀取。模組移除、存取失敗或 polling 暫停後，cache 可能保留最後一次成功的資料；比較 generation 是否持續遞增並讀取該埠 CSR +0x0c 的最近錯誤與失敗次數，可偵測陳舊資料。

所有埠輪詢 128 bytes 時，一輪成功的快取讀取搬移 8,192 bytes 的資料與 768 bytes 的 metadata，共 8,960 bytes。以 125 MHz、32-bit local AXI 而言，理想的單向資料週期上限是 500 MB/s；8,960 bytes 的資料週期最少約 17.9 µs。這個計算未計入 AXI 地址/回應、PCIe 封包、CPU 仲裁、DMA 排程及驅動成本。實際 PCIe 吞吐量需上板量測。若要提高批次效率，可重用已鎖頁的主機緩衝區，將多個 descriptor 排入同一個 submission，於需要採用資料/作出重試決策時等待完成。獨立埠可同時進行 I²C 傳輸。模組資料更新率取決於 I²C 時脈、交易分段、模組 hold-off 與 foreground 存取頻率。

例如 400 kHz 下，128 bytes 分為 16 次 8-byte indexed read 時，每次要傳送三個前置 bytes（器件寫地址、offset、器件讀地址）與八個 data bytes，各占九個 SCL clocks。理想下限約 3.96 ms/埠/輪，另加 START、repeated START、STOP、匯流排空閒與 clock stretching。64 埠使用獨立 SCL/SDA，因此更新 64 個模組的時間可重疊。

## Mailbox 與實體模組

每個 slot 中各欄皆為 u32。相對位置 +0 為 request sequence，+4 為 acknowledgement sequence，+8 為 op，+12 為 offset，+16 為長度，+20 為結果。op 0 是 indexed read，1 是 indexed write，2 是 current-address read，3 設定並啟用 polling，4 暫停並等待該埠 polling 結束。op 6 讀取 FPGA 累積的 CMIS lower bytes 8..13 旗標，op 7 清除指定的旗標位元（write-one-to-clear）；這兩項操作使用相同 staging 且不占用 I²C。命令列以 `clear-flags PORT OFFSET HEXMASK` 表示。結果碼 0 是成功，1 為參數錯誤，2 為忙碌，0x10 OR I²C 錯誤碼表示交易失敗。

`Client.commands({port: Command(...), ...})` 可同批提交多埠操作。範例先查閱全部 slot 是否閒置，依序寫入該埠 staging、從 slot 起點送出 20-byte 參數描述（保留舊 req、ack 及新的 op、offset、len），最後才從相同的 32-byte 對齊起點寫新的 4-byte request sequence。收回所有埠的結果前，firmware 可在其他埠還在傳輸時處理已完成的埠。host 看到 ack 匹配後才讀結果。程式不會因逾時而自動重送寫入。若傳輸中斷，應讀回各 slot 的 req/ack、結果和模組狀態來判斷哪些已完成。背景 polling 使用獨立的 shadow cache，此時 host 可以準備 staging。前景實體交易使用該埠 staging 期間，RTL 會遮蔽該 staging 的讀寫。UART 與 PCIe 使用不同埠時可並行。UART 交易使用每組獨立的 8-byte scratch，其讀寫及旗標命令可在同一埠的一筆 DMA 準備前後交錯，已暫存的 DMA 寫入內容及可取回的 DMA 讀取結果會保留。同一埠的實體交易仍由 firmware 序列化，命令可能回報 BUSY。多個 PCIe 提交者須從寫入 staging 前協調該埠所有權，直到確認命令完成並取回 payload 後才交接。涉及跨命令的 current-address pointer 或上下頁選擇時，所有提交者（含 UART）仍須協調其模組狀態。

```python
from dma_demo import Client, Command

client = Client(transport)
# 兩個模組同時量測，並行等候兩個回覆。
reply = client.commands({0: Command(0, 14, 2), 63: Command(0, 14, 2)})
for port, result in reply.items():
    print(port, result.status, result.data.hex())
# 寫入範例。由呼叫端提供已確認可寫入的偏移與資料。
def write_registers(port, offset, data):
    return client.commands({port: Command(1, offset, len(data), data)})[port]
```

CMIS 的 current address pointer 會受每一次實體 I²C 存取影響。若需連續使用 pointer，先 pause 該埠，再做 indexed read 及一個或多個 current-address read，最後恢復原輪詢範圍。使用 indexed 存取應限制在同一個 128-byte segment，模組指標在該 segment 內迴繞。讀取 Upper Memory 前依模組能力設定對應 bank/page selector，並處理切頁 hold-off。CMIS Table 10-4 的 bank/page change 上限是 10 ms，一般 volatile WRITE 為 10 ms，nonvolatile WRITE 為 80 ms。對有副作用的寫入或不確定已執行的部分寫入，應先查詢裝置狀態。寫命令仍須遵守欄位規定的原子寬度與限制。lower memory 旗標可能 clear-on-read，當前快照描述最近一次讀取的值。 [OIF-CMIS-05.3 §§5.2, 8.2, 10.2, B.1–B.2](https://www.oiforum.com/wp-content/uploads/OIF-CMIS-05.3.pdf)

## 在無 PCIe 硬體的環境驗證

從專案根目錄執行 `python3 -B sim/test_host_dma.py`。測試用記憶體 endpoint 模擬 DMA 完成、發佈時序與 firmware ack，檢查 64 埠快照、發佈競態、未就緒的 port、DWORD 對齊、mailbox 提交順序、sequence 迴繞及逾時寫入。SystemVerilog testbench 另行驗證實際 RTL 的功能。

## PCIe x1 v3.0.1 的驅動與 descriptor

Lattice 的 v3.0 世代 AXI-MM DMA 軟體為 **Jungo WinDriver / latticedma 25.01.00**。該版手冊 Table 1.1 列出 PCIe x1 v3.0.0，v3.0.1 的 release notes 所列更新為 Propel 修正及裝置支援。硬體應使用 v3.0.1 專案和經板卡驗證的 v3.0 世代驅動。x1 原廠示範程式依 0x9C1D device ID 採用 64 KiB local aperture。此專案將 mailbox 和監測資料放在此範圍內的別名，本頁主機程式使用這組別名。25.01.00 的應用程式文件描述互動式 DMA 選單與測試資料格式，本專案未取得可將任意使用者緩衝區交給該版本的 SDK 函式宣告。若要執行 Python 工具，需將前述兩個 transport 方法接到板上實際使用的驅動。Linux `lscpcie_dma` v26.01.00 的官方相容表從 PCIe x1 **3.1.0** 開始。[Jungo 版手冊，FPGA-TN-02386 §§1.3–1.4、3](https://www.latticesemi.com/view_document?document_id=54540) · [PCIe x1 release notes](https://www.latticesemi.com/api/document/download?id=54509) · [Linux 26.01.00 相容表，FPGA-TN-02433 §1.4](https://www.latticesemi.com/api/document/download?id=55274)

若以既有板卡驅動建立一個同步的 local-memory 傳輸，BAR0 的位置和 32-byte descriptor 欄位如下。表內位址為相對於 BAR0 的 byte offset，長度單位是 byte。主機端位址應為驅動取得的 DMA/IOVA 地址，且緩衝區在硬體完整結束前需維持映射。[PCIe x1 IP Guide §§2.7.2–2.7.3](https://www.latticesemi.com/api/document/download?id=52467)

|方向|descriptor 指標 low / high / 連續數|啟動 / 狀態 / 已完成 descriptor 數|
|---|---|---|
|H2F|0x200 / 0x204 / 0x208|0x000 / 0x00c / 0x018|
|F2H|0x300 / 0x304 / 0x308|0x100 / 0x10c / 0x118|

1. 在 32-byte 對齊的 DMA 記憶體中準備單筆小端序 descriptor。DWORD 0 的 bit 0 設 EOP，bit 1 依驅動的完成通知方式設定。DWORD 1 放傳輸長度。DWORD 2–3 是下一個 descriptor 的低/高位，單筆 EOP 可填 0。DWORD 4–5 放來源位址低/高位，DWORD 6–7 放目的位址低/高位。來源與目的須 32-byte 對齊，長度為 4 的倍數。
2. H2F 時來源是已映射的主機資料，目的為表中 FPGA local address。F2H 時對調。將 descriptor（及 H2F payload）同步給裝置，寫入對應方向的 descriptor 指標與連續數 1，依主機平台的記憶體順序要求完成屏障後將啟動寄存器 bit 0 設為 1。
3. 依驅動的完成機制讀取對應方向狀態。bit 1 表示 EOP 完成，bits 11..3 內含長度、位址及匯流排等錯誤。多個狀態位元是 read-to-clear，應由同一驅動讀取並保留結果。單筆交易須確認完成數為 1 且無錯誤。F2H 完成後依平台規則同步資料給 CPU。傳輸逾時或 link reset 時，先停止或重置該通道，確認 DMA 已停止後再釋放映射。
