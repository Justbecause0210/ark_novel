# Flutter 回归测试索引

以 [5900363](https://github.com/chenshi221/ark_novel/tree/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test) 的 1,430 个用例为基准，参数化用例按实际运行的变体计数。

## 好测试

下列 253 个用例在本地开发中曾暴露错误，或验证过能复现旧实现的问题。精简时保留这些行为。统计窗口为 2026-11-27 18:20 至 2026-12-27 18:20 UTC。
同一窗口内的 PR 工作流完成 33 次，全部通过，另有 2 次取消。其中一次取消使前置检查的门禁报错，测试步骤未运行。编译错误、进程中断和机器负载引起的计时超限不作为回归证据。

按修复提交和基准版本的测试声明定位。文件名省略 `test/next/` 和 `_test.dart`。括号内标出同一行中有记录的变体，按基准文件的声明顺序从 1 开始。

| 修复提交 | 原先能触发的错误 | 文件和行号 | 用例数 |
| --- | --- | --- | ---: |
| [862b1c3](https://github.com/chenshi221/ark_novel/commit/862b1c3) | 旧备份覆盖本机更新开关 | [`backup`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/backup_test.dart#L120) 120, 135 | 4 |
| [862b1c3](https://github.com/chenshi221/ark_novel/commit/862b1c3) | 下载失败后响应流未取消，交错下载共用临时文件，迟到任务改写检查结果，缓存目录丢失后提示有误 | [`app_release`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/app_release_test.dart#L179) 179（1, 2, 4, 5, 6）, 228, 238, 261<br>[`app_update`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/app_update_test.dart#L268) 268, 286, 303, 321, 348, 546, 575, 595（1）, 610 | 19 |
| [b92d2be](https://github.com/chenshi221/ark_novel/commit/b92d2be) | 远端目录异常时误上传或清理，附件替换后导出错误，旧照片转码和相邻书签同步出错 | [`sync_backup_search_opt`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/sync_backup_search_opt_test.dart#L281) 281, 297, 450, 470, 520, 713, 735, 772, 847, 1032<br>[`backup`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/backup_test.dart#L154) 154<br>[`export_book`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/export_book_test.dart#L195) 195, 245 | 13 |
| [b92d2be](https://github.com/chenshi221/ark_novel/commit/b92d2be) | 连续进度版本冲突，书签墓碑误删，评分清空未转发，备份、搜索和缺图导出校验失效 | [`sync_backup_search_opt`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/sync_backup_search_opt_test.dart#L681) 681, 750, 761, 779, 802, 865, 894, 1004, 1024, 1055, 1173, 1214, 1233 | 13 |
| [9a9f7cd](https://github.com/chenshi221/ark_novel/commit/9a9f7cd) | 书签预览改写进度，受限提示混入缓存，朗读设置未生效就开播，停止后回调滞留 | [`reader_state_opt`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_state_opt_test.dart#L429) 429, 446, 465, 505, 529, 552, 563, 790, 809, 818, 850, 869, 876 | 19 |
| [8af7fec](https://github.com/chenshi221/ark_novel/commit/8af7fec) | 账号切换后旧响应覆盖 Cookie，清理与新会话并发，日志未完整脱敏，锁章与目录更新丢失本地数据 | [`network_cache_opt`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/network_cache_opt_test.dart#L249) 249, 372（1）, 425, 439, 548, 566, 593, 636, 668, 842, 928, 1050, 1072, 1095, 1119, 1142, 1377, 1392<br>[`api_cache`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/api_cache_test.dart#L187) 187 | 22 |
| [086b7e3](https://github.com/chenshi221/ark_novel/commit/086b7e3) | 过期预解码仍生效，缓存未清掉，自动超分阻塞手动请求，封面、书架角标和云层显示不正确 | [`image_shelf_opt`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/image_shelf_opt_test.dart#L317) 317, 338, 365, 470, 497, 526, 544, 562, 605, 632, 653, 733, 751, 789, 873, 892, 1046, 1137, 1246 | 23 |
| [dab912b](https://github.com/chenshi221/ark_novel/commit/dab912b) | 同步后的规则、人物或共享头像被误改，插图卷进度、同名卷定位和跨年统计不正确 | [`pages_integrity_opt`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/pages_integrity_opt_test.dart#L171) 171, 195, 218, 228, 266, 294, 309, 327, 472, 624（1）, 828, 856, 877, 903 | 18 |
| [dab912b](https://github.com/chenshi221/ark_novel/commit/dab912b) | 同步编辑被覆盖，空卷仍能起读，缓存状态不刷新，离页后异步操作访问已销毁的页面 | [`pages_integrity_opt`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/pages_integrity_opt_test.dart#L353) 353, 380, 388, 430, 449, 455, 516, 583, 650, 670, 734, 759, 807 | 14 |
| [07925e1](https://github.com/chenshi221/ark_novel/commit/07925e1) | 重新起拖翻错页，双页错位，滚动恢复覆盖手动定位，插图墙异常或过期操作覆盖新状态 | [`reader_render_opt`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_render_opt_test.dart#L113) 113, 131, 138, 152, 160, 168, 173, 195, 209, 249, 268, 288, 316（2）, 326, 345, 361（1）, 397, 413, 430, 443, 456（1, 2, 3, 4, 5）, 503, 520, 537, 558, 602, 630, 663 | 36 |
| [8e09619](https://github.com/chenshi221/ark_novel/commit/8e09619) | 翻页卷边停止跟手，反向卷页位置错误或弧顶出现黑刺 | [`page_turn`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/page_turn_test.dart#L93) 93, 134, 151, 173, 192, 205, 218, 237, 253 | 12 |
| [05e2789](https://github.com/chenshi221/ark_novel/commit/05e2789) | 单次触控板手势翻过多屏，连续翻页漏翻 | [`reader_gestures`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_gestures_test.dart#L7) 7<br>[`reader_ux`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_ux_test.dart#L694) 694（2, 3） | 3 |
| [23a0da8](https://github.com/chenshi221/ark_novel/commit/23a0da8) | 本书取消变色误伤其他词或高亮 | [`rules`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/rules_test.dart#L41) 41<br>[`reader_ux`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_ux_test.dart#L942) 942 | 2 |
| [10f1999](https://github.com/chenshi221/ark_novel/commit/10f1999) | 预加载完成后仍重新请求，停留较久后无法离线续读 | [`reader_ux`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_ux_test.dart#L718) 718（1）, 757, 771, 782, 789, 798, 812, 850 | 8 |
| [af55306](https://github.com/chenshi221/ark_novel/commit/af55306) | 左右抽书时封面位置不对称，跨中点时原组件被卸载 | [`shelf_spine`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/shelf_spine_test.dart#L311) 311 | 1 |
| [3a50ff2](https://github.com/chenshi221/ark_novel/commit/3a50ff2) | 书已滑出范围仍预热封面 | [`shelf_spine`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/shelf_spine_test.dart#L115) 115 | 1 |
| [67f0d80](https://github.com/chenshi221/ark_novel/commit/67f0d80) | 两端对齐的跨页行未排满版心 | [`reader_typography`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_typography_test.dart#L99) 99, 179 | 5 |
| [67f0d80](https://github.com/chenshi221/ark_novel/commit/67f0d80) | 新增同步设置没有通过白名单校验 | [`sync_validation`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/sync_validation_test.dart#L8) 8 | 1 |
| [b49849b](https://github.com/chenshi221/ark_novel/commit/b49849b) | 一条错误的统计记录导致整份恢复失败 | [`backup`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/backup_test.dart#L456) 456 | 1 |
| [ac4b71f](https://github.com/chenshi221/ark_novel/commit/ac4b71f) | 异常的评分时间戳中断合并 | [`sync`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/sync_test.dart#L733) 733 | 1 |
| [9abd1b8](https://github.com/chenshi221/ark_novel/commit/9abd1b8) | 未编辑备注也生成删除记录 | [`characters`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/characters_test.dart#L179) 179 | 1 |
| [817c349](https://github.com/chenshi221/ark_novel/commit/817c349) | 首屏原图下载被串行阻塞 | [`image_trim`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/image_trim_test.dart#L53) 53 | 1 |
| [7ee838d](https://github.com/chenshi221/ark_novel/commit/7ee838d) | 验证失败后冷却期提示丢失原因 | [`image_trim`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/image_trim_test.dart#L421) 421 | 1 |
| [7bddd70](https://github.com/chenshi221/ark_novel/commit/7bddd70) | 刷新时碰上同步误报失败 | [`library_mutations`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/library_mutations_test.dart#L374) 374 | 1 |
| [6d1a1c1](https://github.com/chenshi221/ark_novel/commit/6d1a1c1) | 清理离线章节前缺少二次确认 | [`startup_error`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/startup_error_test.dart#L6) 6 | 1 |
| [a27a64e](https://github.com/chenshi221/ark_novel/commit/a27a64e) | 旧设备或恢复旧备份后错误上传 | [`sync`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/sync_test.dart#L661) 661, 693 | 2 |
| [d7e67f9](https://github.com/chenshi221/ark_novel/commit/d7e67f9) | 备注重复写入、版本倒退、删除重复生成墓碑 | [`note_versions`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/note_versions_test.dart#L58) 58, 76, 115 | 3 |
| [d15999f](https://github.com/chenshi221/ark_novel/commit/d15999f) | 手势被打断后位置或书签状态错误，连续翻页后不能选词 | [`reader_gestures`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_gestures_test.dart#L31) 31, 57, 115<br>[`paged_drag`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/paged_drag_test.dart#L55) 55, 77（1）, 97（1, 2, 5, 6） | 10 |
| [a0db311](https://github.com/chenshi221/ark_novel/commit/a0db311) | 朗读结束后未释放原文，切章后旧视图仍能导航 | [`reader_ux`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_ux_test.dart#L203) 203<br>[`reader_memory_lifecycle`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_memory_lifecycle_test.dart#L23) 23（2） | 2 |
| [16ce995](https://github.com/chenshi221/ark_novel/commit/16ce995) | 无效目录覆盖离线页面 | [`api_cache`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/api_cache_test.dart#L88) 88 | 1 |
| [c9b064c](https://github.com/chenshi221/ark_novel/commit/c9b064c) | 退出同步页时旧草稿抢先保存，返回键丢失书架状态，更新提醒抢占阅读页或重复弹出 | [`pages_polish`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/pages_polish_test.dart#L490) 490, 507, 564, 597, 622（2）, 644, 673 | 11 |
| [ba90bca](https://github.com/chenshi221/ark_novel/commit/ba90bca) | 统计删除中断后重复合并了已删除的阅读时长 | [`sync`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/sync_test.dart#L966) 966 | 2 |
| [67f0d80](https://github.com/chenshi221/ark_novel/commit/67f0d80) | 切换夜间再返回时丢失原有背景选项 | [`reader_ux`](https://github.com/chenshi221/ark_novel/blob/59003631aa13282bff0c49d51e7bf3ad32b42d3a/test/next/reader_ux_test.dart#L1614) 1614 | 1 |

## 其余用例的取舍

本轮逐条核对其余 1,177 个用例。下表按基准版本的原行号列出删除和精简范围，其余 1,131 个保留。变体按上表相同口径计数。只隔离测试数据或调整存放位置的用例仍算保留。

| 处理 | 基准文件与行号 | 原因 |
| --- | --- | --- |
| 删除 3 | `motion` 712、740、803 | 在并发调试进程里测单帧墙钟时间会混入调度开销。动画打断、归位与进度插值另有行为断言。 |
| 删除 2 | `meta_cache` 99、`volume_cover_queue` 154 | 字典卸载与连续三次失败停发请求已有覆盖。保留的队列用例还验证备用封面不会写入持久存储。 |
| 删除 3 | `memory_optimization` 172、`shelf_spine` 816、`novel_page` 487 | 对象身份无法证明字节已释放，任意画布个数无法证明长标题被截断，空失败表也无法验证过期时间。 |
| 精简 14 | `motion` 314、662、776 | 12 组页面组合缩至 4 组，另有 27 个逐页尺寸用例。保留进度中间值，按日期和柱数检查统计图切换。 |
| 精简 8 | `image_shelf_opt` 675、`image_trim` 210、278、`network_resilience` 60、78、`volume_cover_queue` 176、226、265 | 真正触发封面失败并验证过期边界，收紧 404 断言，验证请求时序和取消，等封面就绪通知。 |
| 精简 8 | `pages_polish` 225、320、711、777、995、`reading_widget` 82、`reader_enhancements` 277、`unlock` 338 | 检查实际书目、搜索输入、设置、事件、进度与交互，移除旧文案、旧组件及框架应答断言。 |
| 精简 2 | `shelf_3d` 60、96 | 在封面中心触发手势，核对完整回调序列，防止沿用上一次打开的记录。 |
| 精简 6 | `reader_ux` 1427、1787、`hant` 91、`meta_cache` 24 | 保留读者菜单布局、拖动预览、字典卸载和数据迁移，去掉旧菜单文字、赋值结果和静态类型检查。 |
