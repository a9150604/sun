# Radiant 2025.2.1 的 QuestaSim RTL 模擬

這套 `.do` 使用 QuestaSim 的 SystemVerilog 編譯器、專案隨附的 PicoRV32 韌體與 CMIS 腳位模型。`soc-uart` 從 UART RX 送入命令，`dma-soc` 從 DMA 的 AXI 介面送入主機命令，兩者都會經過 PicoRV32 並存取模擬的 OSFP。執行這兩個測試只需要專案原始碼、`firmware/firmware.hex` 和可用的 QuestaSim 授權，無須先產生 PCIe IP 或執行 FPGA 綜合。

## 在圖形介面執行第一個測試

1. 開啟 Radiant 隨附的 **QuestaSim Lattice Edition**。最快的方式是從安裝目錄啟動 `vsim -gui`，Windows 的程式在 `<Radiant>/questasim/win64`，Linux 在 `<Radiant>/questasim/linux_x86_64`。若已用 Radiant 的 **Tools → Simulation Wizard → QuestaSim → RTL** 開啟模擬器，請在既有模擬結束後使用該視窗，或另開空白模擬器。以下指令輸入 **QuestaSim 的 Transcript**。[Radiant 2025.2.1 Help](https://www.latticesemi.com/api/document/download?id=55114#page=195)
2. 將以下 `cd` 改為自己下載的 `certus_nx_osfp64` 目錄。Windows 的 Tcl 路徑可使用 `/`，花括號可保留空格。`soc-uart` 會編譯、載入測試並執行到結束。

   ```tcl
   cd {D:/FPGA Projects/sun/certus_nx_osfp64}
   source sim/questa/run.do
   osfp_run gui soc-uart
   ```

3. 在 Transcript 查看測試結果，再於 Wave 視窗檢查 UART 命令、CPU 的 MMIO 存取和 SCL/SDA。要追一筆 PCIe 來源的命令，改跑 `osfp_run gui dma-soc`，從 AXI 寫入 mailbox 追到 I²C 腳位。`osfp_cases` 可列出案例名稱。在專案根目錄也可用 Questa 的 `do sim/questa/run.do` 載入同一份指令。

### 從時間零開始看波形

```tcl
osfp_load dma-soc
run 100 us
osfp_check
```

`osfp_load` 編譯並載入指定案例，在時間零準備波形。`run 100 us` 便於先放大開機區段。`osfp_check` 會從當前時間繼續並檢查 testbench 的完成旗標。GUI 保留最後的模擬狀態，方便用游標量測。韌體案例會模擬許多 CPU 週期，工具列的預設 Run 長度只會向前推進一小段。例如 `soc-uart` 的完整測試約在模擬時間 1.323 秒結束。

在 `dma-soc` 波形中，先找 `awvalid && awready` 的 mailbox 位址 `0xC020`（埠 1），接著看 `Group 0 command` 的 `host_port`、`desc_word` 和 `submit`，最後比對 `CMIS target` 的 SCL、SDA、START 與 STOP 計數。讀 polling 資料時，`publish && can_publish` 表示韌體在該時脈邊緣成功發佈快照。在 `soc-uart`，可以從 `UART RX bytes` 的 `received` 看到命令到達，到 `UART TX bytes` 的 `tx_data` 查看回覆。

`fw64` 可改看其他組。下例在時間零載入設計後加入第 7 組的訊號，涵蓋第 56–63 埠，並選取 OSFP 56 的模型腳位。

```tcl
osfp_load fw64
osfp_waves tb_fw_64 7
osfp_check
```

## 在終端機跑回歸

在專案根目錄、能呼叫同一套 Questa `vsim` 的 shell 或 PowerShell 執行。建議先跑 `buffers` 確認安裝，再跑 `all`。

```sh
vsim -c -do "onerror {quit -force -code 1}; source sim/questa/run.do; osfp_run batch buffers"
vsim -c -do "onerror {quit -force -code 1}; source sim/questa/run.do; osfp_run batch all"
```

`all` 依序執行下表 12 個 HDL 組態。批次遇錯會停在第一個失敗案例，成功結束回傳 `0`，失敗回傳非零。PowerShell 可用 `$LASTEXITCODE`，Bash 可用 `echo $?` 取得上一個指令的狀態碼。另有獨立的 Python 主機軟體單元測試，可在專案根目錄執行 `python -B sim/test_host_dma.py`。

每個案例成功時會印出 `PASS Questa <案例名稱>`，完整回歸的最後一行摘要以 `PASS Questa 12 case(s)` 開頭。若只跑 DMA 相關項目，`dma` 會執行 AXI target 單元測試，`dma-soc` 才會執行包含韌體的端到端案例。

| 群組 | 案例名稱 | 模擬內容 |
|---|---|---|
| `i2c` | `buffers` | 緩衝記憶體、每 byte 寫入、讀取與預取 |
| `i2c` | `i2c-wire` | 單 byte／burst 的 indexed read、write、current-address read，以及 NACK、stretch、timeout |
| `i2c` | `i2c-group` | 一組 8 個 master 的並行操作與錯誤隔離 |
| `i2c` | `bank64` | 64 埠 MMIO 發令、並行 I²C、前景緩衝區及快照發佈 |
| `i2c` | `bank3` | 預設 3 埠組態，完整低頁分段讀取、中斷與失敗復原 |
| `i2c` | `bank-small` | 每埠 13-byte cache 和 5-byte 前景緩衝區的邊界 |
| `soc` | `soc-uart` | 實際韌體開機、UART 封包、同埠 DMA 資料保留及不同埠並行 |
| `soc` | `fw-slots` | 韌體處理各埠 mailbox、分段、NACK 重試及 polling 發佈 |
| `soc` | `dma-soc` | 從主機 AXI 經 DMA target、mailbox 與韌體到 OSFP 腳位，核對命令與資料 |
| `soc` | `host-control` | 主機寫入權限及 PicoRV32 對 I²C 命令的控制權 |
| `soc` | `fw64` | PicoRV32 韌體對全部 64 埠發令與發佈快照，檢查 CPU 暫停後各埠回到 idle |
| `dma` | `dma-target` | AXI burst、backpressure、連續讀取和位址保護 |

專案的各個 I²C 案例及 CMIS 模型邊界另有[測試說明](../I2C_TESTS.md)。[命令與資料流程圖](../../docs/command-data-flow.svg)可用來對照波形。

## 模擬檔案與問題定位

- **工作目錄**：腳本會切到 `certus_nx_osfp64`，讓 `$readmemh` 可在時間零讀取 `firmware/firmware.hex`。從其他資料夾啟動時也可使用 `source {D:/FPGA Projects/sun/certus_nx_osfp64/sim/questa/run.do}`。
- **編譯與波形輸出**：Transcript 的 `OSFP64 simulation artifacts` 會列出本次的 `sim/build/questa/session-<PID>/`。各工作階段使用自己的 `modelsim.ini`、編譯庫與 `<案例名稱>.wlf`。GUI 預設記錄預選訊號；例如日後要重新開啟 `dma-soc` 的波形，可在終端機執行 `vsim -view "實際路徑/dma-soc.wlf"`。
- **失敗位置**：先看 Transcript 裡第一個 `** Error` 或 `** Fatal` 及當時的模擬時間。若編譯成功但沒有到達該案例最後的比對，腳本會回報 `stopped without reaching the final passing check`。可用 `osfp_load` 重新從時間零載入同一案例，再分段 `run` 定位。
