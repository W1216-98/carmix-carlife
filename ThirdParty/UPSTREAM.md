# 随包引入的上游代码

CarMix 车连的界面、输出路由、设置页、日志页都是 CarMix 自己写的（`App/`）。
底下这些是「协议和接收端」的实现，个人无法从零重写，以源码形式随包引入，并保留原作者署名：

| 目录 | 来源 | 许可 |
| --- | --- | --- |
| `Vendor/CarLifeKit` | huaungwj/HondaCarlifeToCarplay | AGPL-3.0 |
| `Vendor/LocalCarPlay` | huaungwj/HondaCarlifeToCarplay（本机 CarPlay 接收，上游含 TDSCarKit 派生代码） | AGPL-3.0 |
| `Vendor/Engine` | 同上工程的编排层，CarMix 暂作引擎薄层调用，后续替换 | AGPL-3.0 |

AGPL-3.0 全文见仓库根目录 `LICENSE`。
