# 64 埠資源估算

以下是 Yosys 0.52、`synth_nexus -family lfd2nx`、保留階層的 technology mapping 結果。SoC 使用 125 MHz 時脈參數、64 個埠、每埠 128 bytes 的雙緩衝 polling cache、128 bytes foreground staging，每組一份獨立的 8-byte UART scratch，以及隨專案附上的 PicoRV32 firmware（SHA-256 開頭 `d5336dd225be`）。125 MHz 在此用於計算計數器與 UART/I²C 除頻；實際時脈裕量須以 Radiant 的 post-route timing report 確認。

| 已合成的設計 | LUT4 | WIDEFN9 | CCU2 | DPR16X4 | 各型 PFU FF 合計 | 18 Kbit EBR |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| osfp_soc | 24,099 | 4,826 | 1,006 | 640 | 8,944 | 41 |
| osfp_dma_target | 245 | 34 | 89 | 20 | 89 | 0 |

各欄為不同的映射 primitive。一個 WIDEFN9、CCU2 或 DPR16X4 可使用多個實體 LUT 位置，最後的 packing 依工具與實作而定。可在 hierarchy report 核對八個 `osfp_group`，每一組含八個獨立 I²C 狀態與一組共享 RAM。每一組 cache 佔一個 PDPSC16K，每一組 staging 佔兩個 DP16K，總計為 24 個 EBR。每組的八條 I²C bus context 在 125 MHz 的設定下有 64 bits × 8，Yosys 對該組的 engine 本身映射出 16 個 DPR16X4。快取與序號讀取使用主機端 DMA 資料路徑，不需逐字經 PicoRV32 轉送。

LFD2NX-65 的 65K logic cells 對應 54,166 LUT4，另有 432 Kbits distributed RAM、2,304 Kbits EBR（128 塊）、1,024 Kbits LRAM。BG484 的 package 表列 371 個可用 I/O 與一條 PCIe lane。 [Lattice 產品選型指南](https://www.latticesemi.com/view_document?document_id=9) · [Certus-NX Family Data Sheet，裝置選型表](https://www.latticesemi.com/api/document/download?id=52890)

PCIe x1 IP 手冊附錄 A 在 LFD2NX-40 的 1×1 EP DMA AXI-MM 範例列出 7,187 LUT4、6,544 PFU registers 與 32 個 EBR，並說明 LFD2NX-65 等系列的數值相近。若實際 IP 配置也使用 32 個 EBR，SoC 與 IP 合計約為 73/128 個 EBR。請在 Radiant 2025.2.1 產生 IP 後，檢查整個 top 的 Map Resource Usage、pin placement 和 timing。此處的數值僅涵蓋表列的 application RTL 與手冊的 IP 範例。Project Oxide 的 device database 尚未列出此特定 -65 封裝，沒有該目標的開源 P&R 或 bitstream 紀錄。 [PCIe x1 IP 手冊附錄 A](https://www.latticesemi.com/api/document/download?id=52467) · [Project Oxide 裝置資料庫](https://github.com/gatecat/prjoxide-db/blob/master/devices.json)

## 重跑技術映射

在專案根目錄以含 Nexus backend 的 Yosys 0.52 與 ABC 執行。報告最後的 design hierarchy totals 包含所有子執行個體。

```sh
yosys -l /tmp/osfp-soc-map.log -p '
    read_verilog -sv third_party/picorv32.v rtl/osfp_uart.sv rtl/osfp_i2c.sv rtl/osfp_buffers.sv rtl/osfp_bank.sv rtl/osfp_soc.sv
    chparam -set CLK_HZ 125000000 osfp_soc
    synth_nexus -noflatten -family lfd2nx -top osfp_soc -noiopad
    stat
'
yosys -l /tmp/osfp-dma-map.log -p '
    read_verilog -sv rtl/osfp_dma_target.sv
    synth_nexus -family lfd2nx -top osfp_dma_target -noiopad
    stat
'
```

## PCIe top 的跨階層映射

同一版本 Yosys 對 `osfp_pcie_top` 展平後的結果如下。合成包含 v3.0.1 的 `LMMI_app_msi` 啟動程式電路、時脈與 reset 控制、具備 64 KiB 緊密位址配置的 DMA AXI target、PicoRV32 SoC 及全部 64 路 OSFP。僅 `osfp_pcie_x1` 為 black box。時脈參數由 PCIe top 傳入 125 MHz。

| LUT4 | WIDEFN9 | CCU2 | DPR16X4 | INV | PFU FF | EBR |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 17,677 | 6,631 | 1,187 | 660 | 6,628 | 8,910 | 41 |

EBR 細分為 16 個 DP16K 與 25 個 PDPSC16K。此表和上面的保留階層結果使用不同的邏輯最佳化邊界。PCIe IP 內部、實際 I/O placement、時脈路由與佈線後 Fmax 需由完整的 Radiant 流程取得。

在專案根目錄重跑時，從 Radiant 產生的 IP 輸出取得 `osfp_pcie_x1` 的 Verilog 模組宣告（包含埠方向和寬度），將該宣告存成 `/tmp/osfp_pcie_x1_ports.v`，在埠清單後直接以 `endmodule` 結束。以下 `-lib` 會讓該宣告成為面積估算的 black box。請從已安裝的 v3.0.1 IP 目錄將 `testbench/PCIE_DMA/LMMI_app.v` 複製至 `/tmp/LMMI_app.v`，以納入原廠啟動電路。

```sh
yosys -l /tmp/osfp-pcie-map.log -p '
    read_verilog -lib /tmp/osfp_pcie_x1_ports.v
    read_verilog /tmp/LMMI_app.v third_party/picorv32.v
    read_verilog -sv rtl/*.sv radiant/osfp_reset_sync.sv radiant/osfp_pcie_top.sv
    synth_nexus -family lfd2nx -top osfp_pcie_top -noiopad
    stat
'
```
