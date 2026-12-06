# ExHyperV 合盘契约 v2（固实模块包与单源精简扩展）

每个 Release 提供单文件静态归档 `linuxpv-bundle-x86_64-VERSION.zip`、`linuxpv-bundle-aarch64-VERSION.zip`、纯源码 ZIP 与 `SHA256SUMS`（在线获取与离线导入共用同一静态 ZIP 资产）。先按清单校验完整 ZIP。Windows `OSArchitecture` 的 `X64` 对应 `x86_64`，`Arm64` 对应 `aarch64`。检查 ZIP 根的 `manifest.json`，拒绝不匹配的 `arch` 或不支持的 `schemaVersion`（当前主契约为 `2`，宿主与来宾同时向下兼容 `1`）。

```json
{
  "schemaVersion": 2, "arch": "aarch64", "version": "v0.3.0",
  "libraries": {"libdxcore.so":"<sha256>", "libd3d12.so":"<sha256>", "libd3d12core.so":"<sha256>"},
  "probeSha256":"<sha256>",
  "modulesArchive":"prebuilt/modules.tar.xz",
  "modulesSha256":"<sha256>",
  "kernels":[{"arch":"aarch64","release":"<uname -r>","name":"dxgkrnl","vermagic":"<modinfo -F vermagic>","srcversion":"<modinfo -F srcversion>","sha256":"<sha256>","targets":["debian-12"]}]
}
```

将 ZIP 解到新的暂存目录。保留 `lib/`、`kernel/`、`guest/`、`prebuilt/index.json`、`prebuilt/modules.tar.xz`（`schemaVersion: 1` 为逐目录 `prebuilt/ARCH/RELEASE/dxgkrnl.ko`）、`LICENSE` 与根目录引导脚本 `setup`（转发至 `guest/setup`）。`prebuilt/index.json` 与 `manifest.kernels` 相同，记录经 `strip --strip-debug` 剥离 DWARF 调试段后的单模块 SHA-256。宿主侧直接校验 `prebuilt/modules.tar.xz` 的 XZ 魔数（`FD 37 7A 58 5A 00`）与 `modulesSha256` 并原样入盘；来宾侧 `gpupv-guest` 核对整包哈希后按需流式提取匹配当前 `uname -r` 的单个 `dxgkrnl.ko`，再执行单模块 SHA-256、ELF64 `ET_REL`、`modinfo` 与符号 CRC 校验。ELF 为小端 64 位，`x86_64` 的 `e_machine` 为 `62`，`aarch64` 为 `183`；模块为 `ET_REL (1)`，运行库为 `ET_DYN (3)`，探针与工具可为 `ET_EXEC (2)` 或 `ET_DYN (3)`。

## 宿主包闭包、ELF 动态解析与去 PE 瘦身

1. **PnP 闭包定根**：同时支持 `Display` 与 `ComputeAccelerator` 两类可分区设备，按物理 PnP 实例 ID 合并重复的 Hyper-V 分区接口路径（如主接口与 `\GPUPARAV`）。对每张已选卡，收集主绑定 INF、PnP 已应用的扩展包（`DEVPKEY_Device_ExtendedConfigurationIds`）、递归的 `SoftwareComponent` 子设备包，以及当前生效 `InfSection`（含 `Needs` 关联节）声明的 `CopyINF` 伴随包。多版本伴随包候选依次按内嵌 INF 摘要、已绑定 PnP 组件身份、主包 `DriverVer` 消歧；仍无法唯一确定时立即报错。已安装 `FileRepository` 包目录按全包目录扫描，不做子目录裁剪。
2. **按文件头筛选与精简复制**：遍历闭包包目录，跳过重解析点：
   - **目标 Linux ELF**：64 位小端、`e_machine` 匹配目标来宾、`e_type` 为 `2` 或 `3`，原样保留在 `drivers/<PackageDir>/<RelPath>`。结合 `e_type == 2` 或 `PT_INTERP` / `DF_1_PIE`（无 `SONAME` 且无 `.so` 后缀）识别可执行工具（如 `nvidia-smi`、`nvidia-ngx-updater`）。
   - **异构 CPU/DSP 与 GPU 着色器 ELF 区分**：仅对非目标宿主 CPU 架构及已知协处理器固件黑名单（如 Qualcomm Hexagon DSP `EM_HEXAGON = 164`、NVIDIA 宿主侧 GSP 固件 `EM_RISCV = 243`）静默跳过不入盘；对 GPU 设备着色器容器 ELF（如 `EM_CUDA = 190`、`EM_INTELGT = 205`、`EM_AMDGPU = 224`）及其他未知数据型 ELF 默认原样保留在 `drivers/<PackageDir>/` 中（仅不导出到 `lib/` 软链）。
   - **Windows 专有载荷剔除与 NGX 豁免**：经 `MZ` 与 `PE\0\0` 双重签名确认的 Windows PE 二进制（`.dll`、`.sys`、`.exe`）、目录签名缓存（`.cat`、`.pnf`）及 `dxg_on_android.cab` 默认不拷入 `drivers/`，但豁免保留 `*nvngx*.dll`（如 `_nvngx.dll`、`nvngx.dll`、`nvngx_dlss*.dll`）以兼顾未来 Wine / Proton DLSS 场景；其余所有非 PE 数据文件（如 `nvcubins.bin`、`nvoptix.bin`、`.bin`、`.json`、`.inf`）按原相对路径完整保留。
3. **动态段（`PT_DYNAMIC`）公开名与 Loader 裁决**：解析每个目标 ELF 的 `DT_SONAME` 与全部 `DT_NEEDED`，结合原文件名与适用架构节 `11,lxss\lib` 的显式 INF 别名生成 `/usr/lib/wsl/lib` 公开名表：
   - 同作用域内 `*_loader.so*` 对同 `SONAME` 与去 `_loader` 词干拥有最高优先级（例如 `libcuda.so`、`libcuda.so.1`、`libcuda.so.1.1` 均指向 `libcuda_loader.so`，`libnvidia-ml.so`、`libnvidia-ml.so.1` 均指向 `libnvidia-ml_loader.so`）；被 loader 接管的底层实现文件仅保留在 `drivers/<PackageDir>/` 下供 loader 按路径加载，不直接平铺进 `lib/`，避免来宾 `ldconfig` 反向覆盖软链。
   - 非 `lib*` 前缀但带有不同 `DT_SONAME` 的运行库（如高通 X1/X2 的 `qcgpuarm64compilercore.so -> liba4xcompiler.so`、AMD 的 `amdxc64.so -> amdxc64.so.1`）自动发布其 `DT_SONAME` 映射，弥补 `ldconfig` 只扫描 `lib*` 文件名的限制。
   - 跨包、跨卡合并时，同一公开名只接受相同 SHA-256，内容冲突或覆盖微软基础库名称立即报错。
   - 对所有目标 ELF 校验包内 `DT_NEEDED` 依赖闭包；缺失厂商内部 `.so` 时在宿主侧直接阻断制盘。

## `device.json` 与双向兼容落盘

在根目录写 `device.json`。在保留 `schemaVersion: 1` 原有 `adapters` 字段的同时，推荐附带单源相对链接表 `links` 与可执行工具列表 `executables`：

```json
{
  "schemaVersion": 1,
  "arch": "x86_64",
  "adapters": [
    {
      "device": "PCI\\VEN_8086&DEV_9A49...",
      "name": "Intel(R) Iris(R) Xe Graphics",
      "version": "32.0.101.6876",
      "package": "iigd_dch.inf_amd64_..."
    }
  ],
  "links": {
    "libigd12umd64.so": "../drivers/iigd_dch.inf_amd64_.../libigd12umd64.so",
    "libigdfcl.so.2": "../drivers/iigd_dch.inf_amd64_.../libigdfcl.so"
  },
  "executables": []
}
```

- **新版单源模式**（默认）：当来宾安装器支持 `links` 物化时，ISO 的 `lib/` 仅存放 3 个微软运行库，厂商 ELF 仅在 `drivers/<PackageDir>/...` 保存一份；来宾 `gpupv-guest install` 校验目标位于 `drivers/` 内且架构匹配后，在 `/opt/hyperv-linux-gpupv/lib/` 下生成相对符号链接并赋予工具 `0755` 权限。
- **双向兼容回退**：
  - 若宿主配合旧版部署包 ZIP 制盘（来宾脚本尚不支持 `links`），`gpupv-host.ps1` 自动将解析后的公开名实体文件写入 `lib/`；
  - 若新版来宾安装器运行在仅含 `adapters` 与实体 `lib/` 的旧式 v1 光盘（如现有 ExHyperV 2.0.0 生成的介质）上，`gpupv-guest` 自动扫描 `drivers/` 的 ELF `PT_DYNAMIC` 补齐缺失的 `DT_SONAME`、无版本 loader 软链与工具执行权限。

生成卷标 `GPUPV` 的 UDF 光盘，按规范化 PnP 实例集合核对目标 VM 的 GPU 分区后挂载。PowerShell 示例（支持 Windows PowerShell 5.1+ 与 PowerShell 7+）：

```powershell
./host/gpupv-host.ps1 list
./host/gpupv-host.ps1 iso -Bundle .\linuxpv-bundle-x86_64-v1.0.0.zip -Gpu @('NVIDIA GeForce RTX 2060','Intel(R) Iris(R) Xe Graphics') -Output .\local.iso -VMName 'your-vm'
```

来宾单行安装（将光盘挂载到 `/mnt` 并运行根目录 `setup` 引导至 `guest/setup`）：

```sh
sudo mount -L GPUPV /mnt && sudo sh /mnt/setup
```

## 接入与验收

Windows Dev Kit 2023 的新建 ARM64 来宾在 WMI 中读回高位基址 65024 MiB、高位大小 512 MiB、低位大小 512 MiB。以默认高位窗口结束地址 `E = base + size` 计算，实测可用配置为 `HighMmioGapBase = E − 32768`、`HighMmioGapSize = 32768 − 1024`、`LowMmioGapSize = 3584`，各值以 MiB 计。在这台宿主上高位窗口覆盖 `[32768, 64512)` MiB，顶部保留 1024 MiB，Adreno 计算回读 64/64。[WMI 与计算记录](../artifacts/reports/arm64-expanded/mmio-trace/sampling.md)

同一 `uname -r` 和 `vermagic` 可能对应不同的发行版内核 ABI。预编译模块还会与当前内核随附的 Hyper-V 模块比对共同引用的符号 CRC。发现差异后使用该来宾的内核头文件进行源码构建。[Ubuntu GA 与 HWE 对照](../artifacts/reports/arm64-expanded/ubuntu-26.04-ga/abi-comparison.txt)

来宾 `gpupv-guest doctor` 在安装前直接解析光盘内微软运行库与厂商 ELF 的 `DT_NEEDED` 及 `DT_VERNEED` 符号版本（如 `GLIBC_2.29`、`GLIBCXX_3.4.26`），对照来宾系统库的 `DT_VERDEF` 导出版本：包内厂商依赖缺失或微软核心库 ABI 不满足时直接阻断安装；单卡/多卡厂商库相对旧版来宾系统库的符号版本缺口作为明确 ABI 诊断输出，并在 `gpupv-guest verify` 失败时附带精确根因。

ExHyperV 先按目标来宾架构选择 ZIP，用同一发行版本的 `SHA256SUMS` 校验整包，再校验 `manifest.json` 中的每个 SHA-256。合盘时保留 `guest/d3d12-compute`，设置 Linux 可执行权限由安装器完成。可用 `python3 tests/check-bundle.py <zip> <arch>` 在解包前执行与 CI 一致的契约检查；在具备本地驱动语料库的机器上可用 `./tests/Test-DriverCorpusReplay.ps1 -CorpusRoot <corpus-dir>` 对四厂商解包语料执行合盘与依赖闭包回放验证。
