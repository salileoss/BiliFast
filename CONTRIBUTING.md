# 参与贡献

欢迎提 issue 和 pull request。

## 提 issue

- Bug：写清楚怎么复现、机型和系统版本、App 版本（设置页底部），有录屏或截图最好。
- 功能建议：说明想要什么。如果官方 App 里有，附一张官方 App 的截图。

## 提 pull request

1. 从 `main` 拉分支，命名为 `<类型>/<做了什么>`，例如 `fix/sheet-pull-close`。
2. 改完后本地跑一遍：`fvm flutter analyze`、`fvm flutter test`、`fvm dart format lib test integration_test pigeons tool packages/bili_core`。
   - 改了 `packages/bili_core`：在该目录下再跑 `fvm dart analyze` 和 `fvm dart test`。
   - 加了新的中文文案：跑一次 `uv run tools/make_standin_fonts.py`，把 `test/fonts` 一起提交。
3. 标题写成 `<类型>: <改了什么>`（英文，72 个字符以内），按模板填写说明。
4. 用户能感知的改动，在 `docs/release-notes.md` 加一行。
5. 提交前自己把改动再看一遍，结果写在模板的「自查」里：小改动一句话就够，大改动按 AGENTS.md 的格式。用 AI 的话，让它开一个全新的对话只看改动来审。

提交后会自动跑检查（分析、测试、格式）。维护者的审阅意见会用同样的格式贴在 PR 下面，逐条回复后合并。

完整的代码规范、命令和注意事项见 [AGENTS.md](AGENTS.md)。用 AI 写代码的话，让它先读这个文件。

提交的代码以 [GPL-3.0](LICENSE) 发布。
