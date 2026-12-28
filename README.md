# 一加高通机型 Fastboot 线刷脚本

适用于高通骁龙平台、支持 A/B 分区与动态分区（`super`）的一加手机和平板的 Linux 线刷工具。

## 刷机前准备

1. **备份数据**：默认采用全新线刷模式，刷机完成后会清除设备上的全部个人数据。
2. **确认设备状态**：设备已解锁 Bootloader，电量建议保持在 30% 以上。
3. **准备镜像文件夹**：准备好与你的设备型号完全匹配的解包固件目录（内含 `boot.img`、`system.img` 等 `.img` 文件），可放在任意路径或本项目的 `ROMs/` 目录下。
4. **安装工具并直连电脑**：电脑已安装 Android `platform-tools`（`fastboot`），建议使用原装数据线**直接插入电脑主板原生 USB 口**，避免使用 USB 扩展坞。

## 快速开始

### 1. 赋予脚本执行权限

```bash
chmod +x ./flash_oneplus.sh
```

### 2. 设备进入 Fastboot 模式

将设备关机后按住 **音量下 + 电源键**（或在开机且开启 USB 调试时执行 `adb reboot bootloader`）进入 Fastboot 模式，并用数据线连接电脑。

### 3. 先预演检查（推荐）

预演模式不会向设备写入任何数据，可先核对即将刷入的分区与命令：

```bash
./flash_oneplus.sh --dry-run ./ROMs/你的固件目录
```

### 4. 开始线刷

```bash
./flash_oneplus.sh ./ROMs/你的固件目录
```

> 省略路径参数直接运行 `./flash_oneplus.sh` 时，脚本会自动扫描当前目录及 `ROMs/` 等子目录中的镜像文件夹并引导选择。

运行后按提示操作即可：

- 若设备当前位于 Bootloader，脚本会先询问是否重启进入 Fastbootd；
- 核对刷机计划摘要并确认后，脚本会自动完成双槽固件写入、动态分区重建、基带写入、清数据与重启；
- 首次开机初始化通常需要 2~5 分钟，请耐心等待。

## 常见用法

```bash
# 保留用户数据升级（跳过清数据）
./flash_oneplus.sh --keep-data ./ROMs/你的固件目录

# 仅刷入当前活动槽位
./flash_oneplus.sh --slot current ./ROMs/你的固件目录

# 刷入同时关闭 AVB 校验（Root 或第三方内核场景）
./flash_oneplus.sh --disable-avb ./ROMs/你的固件目录

# 仅刷入指定分区（默认不重建动态分区且不清数据）
./flash_oneplus.sh --only boot,init_boot ./ROMs/你的固件目录

# 跳过指定分区
./flash_oneplus.sh --skip splash ./ROMs/你的固件目录

# 保存完整刷机日志
./flash_oneplus.sh --log flash.log ./ROMs/你的固件目录
```

## 参数一览

| 参数                 | 说明                                                                                               |
| :------------------- | :------------------------------------------------------------------------------------------------- |
| `-s, --slot <模式>`  | 刷入槽位：`all`（默认，双槽同时刷写）、`current`（当前槽）、`a` / `b`（指定槽）、`other`（另一槽） |
| `--keep-data`        | 保留用户数据（不执行 `fastboot -w`）                                                               |
| `--wipe`             | 强制执行 `fastboot -w` 清除数据（配合 `--only` 时可用）                                            |
| `--disable-avb`      | 刷入 `vbmeta*` 时关闭验证（`--disable-verity --disable-verification`）                             |
| `--dry-run`          | 预演模式，仅输出将执行的命令，不写入设备                                                           |
| `--skip <分区列表>`  | 跳过指定分区，多个分区用英文逗号分隔                                                               |
| `--only <分区列表>`  | 仅刷入指定分区，多个分区用英文逗号分隔                                                             |
| `--no-super-rebuild` | 跳过 `super` 动态分区清理与重建步骤                                                                |
| `--boot-first`       | 先在 Bootloader 刷入启动与 AVB 分区，再进入 Fastbootd                                              |
| `--bootloader-fw`    | 在 Bootloader 模式刷入底层物理固件                                                                 |
| `--timeout <秒>`     | 模式切换等待超时时间（默认 `60` 秒）                                                               |
| `--serial <序列号>`  | 连接多台设备时指定目标设备序列号                                                                   |
| `--fastboot <路径>`  | 指定自定义 `fastboot` 可执行文件路径                                                               |
| `--log <文件>`       | 将终端输出同步写入日志文件                                                                         |
| `--no-reboot`        | 刷机完成后不自动重启设备                                                                           |
| `-y, --yes`          | 跳过所有交互确认提示                                                                               |
| `-h, --help`         | 查看命令行帮助                                                                                     |

## Linux 提示 `no permissions` 怎么办

如果 `fastboot devices` 或脚本提示 USB 无权限，可执行以下命令配置 udev 规则后重新插拔数据线：

```bash
sudo tee /etc/udev/rules.d/51-oneplus.rules <<'EOF'
SUBSYSTEM=="usb", ATTR{idVendor}=="2a70", MODE="0666", GROUP="plugdev"
SUBSYSTEM=="usb", ATTR{idVendor}=="22d9", MODE="0666", GROUP="plugdev"
SUBSYSTEM=="usb", ATTR{idVendor}=="18d1", MODE="0666", GROUP="plugdev"
EOF
sudo udevadm control --reload-rules && sudo udevadm trigger
```

## 注意事项

- **核对机型与防回滚（ARB）**：请务必确认固件包与设备型号一致，且不低于设备防回滚版本，避免无法开机。
- **中途报错不要重启**：若刷机过程中因连接中断或其他原因报错退出，**请勿立即关机或重启设备**，保持当前界面并检查数据线连接后重新运行脚本。
- **避免使用扩展坞**：大容量镜像传输与模式切换对 USB 稳定性要求较高，请直接连接电脑原生 USB 接口。
