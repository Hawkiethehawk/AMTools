# 图表渲染流程

五张图表使用固定SVG模板和批准的独立国家图渲染器生成。模型或数据处理脚本只输出结构化JSON，不直接生成坐标和SVG。

## 数据输入

以`examples/current-report-data.json`为字段示例，必须包含`global`、`trend`、`category`、`categoryCountries`和`regions`五个对象。

- `global`提供下载侧和收入侧的US、T1、T2、T3、other百分比；每侧合计必须为100%。
- `trend`提供自2026-10-26周起至分析截止周的实际日期和三组等长序列；其他分析范围不变。起始周缺失、不足两个实际周或中间缺周时停止生成，不在等距横轴上隐瞒时间间隔；跨年时日期刻度包含年份。序列值必须是0%–100%的有限数值；默认纵轴为30%–65%，越界时按5个百分点的步长扩展上下限（不超过100%），同步重标八个固定刻度并重算曲线，保持绘图区和刻度位置不变。
- `category`固定7行，提供品类名、下载、收入和覆盖率；长英文品类名在现有品类列内按词换为两行，保持24px字号、列中心和行中心。
- `categoryCountries`固定7行，每行固定5个T2/T3国家代码及其份额，并同时供国家图和国家表使用；长品类名沿用相同的两行适配。
- `regions`固定US、IN、拉美、东南亚4行，数值必须是0%–100%的有限数值；默认坐标上限为35%，越界时依次扩展至70%、100%，同步重标两侧刻度并按新上限重算柱长，保留原绘图区、刻度位置和两侧相同比例；短柱不足以容纳整段白字时改用深色数值，保留真实柱长、原对齐和17px内边距。

## 渲染命令

```powershell
pwsh -File scripts/render-market-charts.ps1 `
  -DataPath examples/current-report-data.json `
  -OutputDir output/charts
```

渲染器会读取`templates/`，写入`01-global.svg`、`02-trend.svg`、`03-category.svg`、`04-countries.svg`和`05-regions.svg`；前三张及第五张依次调用三个归一化脚本，国家图由`render-category-countries-chart.ps1`按同一画布契约生成，最后统一运行`verify-chart-layout.ps1`。只有输出`MARKET_CHART_RENDER: PASS`时，才允许将SVG写入飞书画板。

## 更新原则

更新时只改变JSON中的数据、日期和必要的说明文字。不得复制旧SVG后手工移动节点，不得为单次数据新增独立卡片、调整横向坐标或改变五张图的结构；坐标轴适配只能改变刻度数值和数据图形比例，不裁剪、删除或改写输入数据。
