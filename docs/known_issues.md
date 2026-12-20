# HDB.jl 已知问题记录

本文件记录已发现的 HDB_SDK / 库行为问题，供下次 SDK 更新时复查。

## 问题 1：`hdb_calc_data_items_count` 的 `type_list` 传空串返回 -4

- 记录日期：2026-12-20
- 发现版本：HDB_SDK 20260812.1.0（API 3.0.1，头文件 `HDB_VERSION_STR "3.0.1"`）
- 相关接口：`hdb_calc_data_items_count`、`hdb_client_calc_data_items_count`
- 相关文件：`src/HDB.jl`

### 现象

`hdb_api.h` / `hdb_client.h` 注释说明 `type_list`：

> 数据类型名列表，多个数据类型名之间以逗号(,)分隔。
> 为空字符串时读取所有数据类型的数据记录。

实测 `type_list` 传空字符串（或 `C_NULL`）时接口返回 `HRetCode_InvalidArgument`（-4），
而不是满足条件的记录总数。`symbol_list` 传空字符串则正常。

### 实测记录

在 `test/report_20260807` 和 `Z:/hdb_data/marketdata/tick_20251113` 两个文件上验证，
并用裸 `ccall` 对照（排除 Julia 封装问题），结果一致：

| 调用 | 返回 |
|---|---|
| `hdb_calc_data_items_count(fid, "", "")` | -4 |
| `ccall(..., C_NULL, C_NULL)` | -4 |
| `hdb_calc_data_items_count(fid, "INST.v4_20260807", "")` | -4 |
| `hdb_calc_data_items_count(fid, "", "TDOrder")` | 15729 |
| `hdb_calc_data_items_count(fid, "", "SecurityTick")` | 55753071 |
| `hdb_calc_data_items_count(fid, "", "IndexTick")` | 3528195 |
| `hdb_calc_data_items_count(fid, "", "NotExist")` | -4 |

结论：问题出在 `type_list` 为空，与 `symbol_list` 无关，也与具体文件无关；
传入不存在的类型名同样返回 -4。

### 附带注意

同一线程 `hdb_last_error()` 在该次调用失败后会保留 -4（即使后续其他调用成功也不清零），
判断单次调用结果应看返回值，不要用 `last_error()` 判断。

### 临时应对

- 传具体类型名（类型名可从 `hdb_open_file` 返回的 `data_types` 中用 `hdb_type_name(dts[i])` 取得）。
- 需要“所有类型”总数时，可遍历所有类型分别调用再求和（注意每个文件包含的类型集合不同）。
- 当前封装 `hdb_calc_data_items_count` 未对空 `type_list` 做特殊处理，直接透传库返回值。

### 下次 SDK 更新时复查

1. 重新测 `hdb_calc_data_items_count(fid, "", "")` 是否返回正确总数；
2. 若已修复，移除/更新本文档及封装中相关说明；
3. `hdb_last_error()` 是否会在成功调用后清零，同样复查。
