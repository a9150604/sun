# Radiant 專案與 PCIe DMA 介面

目標為 Radiant 2025.2.1、LFD2NX-65-9BG484I、工業溫度等級。專案建立腳本以完整 OPN `-dev LFD2NX-65-9BG484I` 選擇裝置；ipgen 分別指定 `-p LFD2NX-65 -t CABGA484 -op IND` 與速度等級 `9_High-Performance_1.0V`。IP Catalog 使用的封裝欄位為 `CABGA484`。v3.0.1 的 metadata 列有 LFD2NX-65 與此封裝。 [Lattice v3.0.1 metadata](https://radiantip.latticesemi.com/IP_Repository/extract/latticesemi.com_pcie_x1_3.0.1/metadata.xml)

## 在 Radiant 啟動 RTL 模擬

可直接啟動隨附的 `vsim -gui`，或使用已由 **Tools → Simulation Wizard → QuestaSim → RTL** 開啟的模擬器。在 QuestaSim 的 Transcript 載入專案的 `sim/questa/run.do`。腳本直接編譯 application RTL、PicoRV32、CMIS 行為模型與 testbench，可在產生 PCIe IP 或建立板級工程之前執行。[QuestaSim 圖形介面與批次操作](../sim/questa/README_zh_TW.md)

## 建立專案

從專案根目錄啟動 **Radiant 2025.2.1 Tcl Console**，或在已載入 Radiant 工具環境的 shell 執行 `radiantc radiant/create_project.tcl`。預設使用 50 MHz 的 UART 獨立頂層。以下是 Tcl Console 指令，應在未開啟其他專案時執行。

```tcl
set ::env(OSFP_BUILD) uart
# 若有板卡 PDC，第一次建立前設定實際檔案
# set ::env(OSFP_BOARD_PDC) /path/to/osfp64_uart.pdc
source radiant/create_project.tcl
prj_run Synthesis -impl impl_1
```

PCIe 版本請先安裝 IP Catalog 中的 **PCIe x1 v3.0.1**，在另一個從專案根目錄啟動的 Tcl Console 中執行下列命令。腳本以 ipgen 建立 `osfp_pcie_x1`，並將 .ipx 與 SystemVerilog 加入專案。重新執行腳本會更新 firmware HEX 並開啟既有 RDF。更換既有專案的板卡 PDC 時，請在該 RDF 的 File List 更新約束來源。

```tcl
set ::env(OSFP_BUILD) pcie
set ::env(OSFP_PCIE_IP) /path/to/installed/pcie_x1_3.0.1
# set ::env(OSFP_BOARD_PDC) /path/to/osfp64_pcie.pdc
source radiant/create_project.tcl
prj_run Synthesis -impl impl_1
```

也可以用 GUI 產生同名 IPX 至 `radiant/build/pcie/osfp_pcie_x1/osfp_pcie_x1.ipx`。v3.0.1 選 **DMA only Mode**，其他選項採該版預設。請與產生結果核對以下重要設定。[Radiant User Guide，ipgen 語法與 prj_create 語法](https://www.latticesemi.com/api/document/download?id=54973)

|項目|設定|
|---|---|
|Configuration Mode / Data Interface|DMA only Mode (`USR_DAT_IF_MODE=1`) / AXI_MM|
|Link / Target speed / Functions|x1 / Gen2 / 1|
|H2F、F2H channel|各 1，host-memory descriptors，兩個 descriptor bypass 都關閉|
|DMA local AXI|32-bit data，64-bit byte address，3-bit ID|
|Interrupt / Register BAR|MSI / BAR0|
|DMA Example Design / FLR / CLKREQ port|皆關閉|

`osfp_pcie_top.sv` 直接例化此組態的 IP，AXI 資料來自 `m0_dma_axi_*`。開機時使用 v3.0.1 套件內的可合成 `testbench/PCIE_DMA/LMMI_app.v` 初始化器。Tcl 從本機的產生目錄或安裝目錄匯入該檔，請保留該安裝路徑。Lattice 在 v3.1.1 才修正 GUI 設定轉譯至硬體 EP 的問題，此處依指定版本保留 LMMI workaround。[Lattice PCIe x1 IP release notes](https://www.latticesemi.com/api/document/download?id=54509)

以下引用的是介面依據，實際生成的 .ipx 和工具報告是板級 sign-off 的依據。 [PCIe x1 IP 使用手冊](https://www.latticesemi.com/api/document/download?id=52467)

## 板卡與時脈

|頂層|板卡需要提供的訊號|
|---|---|
|`osfp_uart_top`|50 MHz clk、低有效 board_reset_n、UART TX/RX、64 組 SCL/SDA|
|`osfp_pcie_top`|連續 125 MHz sys_clk_125m、連續 16 MHz aux_clk_16m、100 MHz PCIe 差動參考時脈、RX/TX 對、PERST#、rext/refret、低有效 board_reset_n、UART 與 I²C|

板上若只有不同頻率的振盪器，請以板級 PLL 產生表內時脈，且在 PLL 穩定前保持 board_reset_n 為低。PCIe 頂層中 PicoRV32 與 DMA AXI 共用 sys_clk，UART 可在 PCIe 未連線時操作。aux_clk 同時提供 IP 的 LMMI 時脈。PERST# 同步釋放後，原廠 LMMI 初始化器設定單一 PCIe function、Gen2、1204:9C1D 識別、MSI 與最大 payload 512 bytes，並輪詢 0xF200 bit 4 確認 TX PLL lock。v3.0.1 原始碼在最後的 Link Layer reset-release 暫存器寫入獲接受後設 config_done，該判斷獨立於 dl_link_up。dl_link_up 由原廠模組內的暫存器取樣。頂層於 sys_clk 同步釋放外部 link-layer reset，DMA target 隨後可接受 AXI 交易。主機協商值決定實際使用的 payload。125 MHz 與 16 MHz 分別對應 8000 ps 與 62500 ps 的計時器設定。PERST# 清除 AXI 未完成傳輸，SoC 與其 polling 資料由 board_reset_n 重置。主機重連後應先重新取得 mailbox 序號與完成狀態，再提交新命令。 [Lattice PCIe x1 IP 使用手冊，§2.2–2.3、4.1–4.2](https://www.latticesemi.com/api/document/download?id=52467)

參考專案未提供此板的網表、PDC 或 pinout。上板前需依原理圖將 128 根 I²C 線、UART、時脈與 reset 指定至對應球位，設定各 I/O bank 的 VCCIO、I/O standard，核對專用 PCIe lane、refclk、rext/refret 與 CLKREQ# 板端處置。每條 SCL/SDA 須有與 OSFP 模組電壓相容的外部上拉，並確認 rise time。模組選擇、電源、reset 及低功耗腳由板級電路提供。在 Synplify 檢查記憶體推導、資源利用率、所有時脈的 timing report，完成 P&R、pin 與 clock 審查後再匯出 bitstream。開源合成的 primitive 計數、各組 EBR 配置與重跑方式見[資源估算](area.md)。指定料號的 post-route timing、最終資源及上板 link training、頻寬仍須以 Radiant 與實板驗證。

## DMA 位址和效能

主機透過 BAR0 設定 Lattice DMA 控制器、提供主機端的 DMA-mapped descriptor 與資料緩衝區。descriptor 的 FPGA 端填本專案的 **local byte address**。收到完成通知後才能消費讀取結果或重用緩衝區。使用者空間指標、BAR 實體地址與 local address 分屬不同位址空間。H2F 寫入、F2H 讀回；cache 不需經 PicoRV32 逐 byte 搬運。 [Lattice PCIe x1 IP 使用手冊，§9.1](https://www.latticesemi.com/api/document/download?id=52467)

`osfp_dma_target` 一次接收一筆 AW 和一筆 AR 描述，W/R 各有兩個暫存位置，接受 W 早於 AW，返回同一 ID。兩方向同時要求本地埠時逐 beat 輪替。合法交易為 4-byte 對齊、32-bit INCR、每 burst 1–256 beats、單一 burst 不跨 4 KiB。上層 descriptor 可由 DMA core 切成多個 AXI bursts。對於任意長度 I²C 要求，將尾端資料補到完整 word，將真正的 byte 數交給 firmware。Lattice DMA descriptor 本身、來源與目的位址都需 32-byte 對齊，資料長度須為非零且為 4 的倍數；單一 AXI burst 中間的各 word 仍按 4-byte 遞增。

DMA 可讀取整排 64×128 bytes 的連續影像 (`0xa000..0xbfff`)，從 `0x9000` 與 `0x9100` 取得每埠序號與 metadata 陣列，並在 `0xc000..0xffff` 交換 mailbox。這組 DMA 別名都在原廠 x1 示範程式的 64 KiB 地址範圍內。H2F 可寫 foreground buffer 和 mailbox。PicoRV32 讀取 mailbox 後，逐筆指定 I²C 實體交易，並於整個 polling 範圍完成後寫入發佈命令。AXI 端與內部 SoC host 寫入路徑均限制了控制暫存器與 cache 的寫入來源。非法位址回 DECERR，非支援的 burst 格式回 SLVERR。未啟用的 port 或 slot 內保留位置依 bank 的規則處理。正常 read burst、無 stall/CPU 爭用時，非 IP 模擬驗證 adapter 可連續每週期一個 DWORD。125 MHz 的 32-bit local datapath 對應單向理論 500 MB/s；兩方向共用本地埠。PCIe 協定、host DMA、arbiter、mailbox latency 與實際時序都會影響應用程式吞吐量。

```sh
iverilog -g2012 -s tb_osfp_dma_target -o /tmp/osfp_dma.vvp rtl/osfp_dma_target.sv sim/tb_osfp_dma_target.sv
vvp /tmp/osfp_dma.vvp
```
