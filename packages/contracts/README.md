# AMTools Contracts

跨 AMDC、AMDA 和 orchestrator 的机器可读契约。

## CollectionManifest

`collection-manifest.schema.json` 描述一次采集批次及其可供分析的同步结果。manifest 只包含批次元数据和路径/状态，不包含账号凭据、访问令牌或云资源私密配置。

分析流程必须使用 `status=synced` 的 manifest，并检查 `artifacts.snapshot` 或 `artifacts.workbook` 是否明确绑定到本批次。

## AMDC 固定品类范围

`amdc-category-scope.json` 是 AMDC 与 AMDA 共用的唯一品类契约。采集批次必须完整包含以下七类，不能提交子集或替换为旧标签：休闲、超休闲、Customization & Ringtones、Antivirus & Security、File Management、PDF Editors & Docusign、Browsers & Search Engines。

其中五个英文标签是新版标签，只允许使用切换后、按当前标签路径采集并且有完成批次证据的周度记录；壁纸、Launcher、杀毒软件、清理、文件恢复、PDF阅读器等旧标签不映射、不合并，也不作为新版标签的历史基线。报告必须在“数据范围与口径”中明确披露这条隔离规则。
