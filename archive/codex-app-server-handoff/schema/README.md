# Schema 来源和更新

此目录中的 [协议 Schema](codex_app_server_protocol.schemas.json) 由本机 OpenAI Codex CLI `0.171.0-alpha.13.2` 默认导出，包含协议请求、通知、反向请求和返回定义。文件按字节原样收录。

SHA-256 为 `6207620bfd8e98a03a36330ed5e416b551086b91202f93a3759a937065bf2ca7`。

```powershell
codex --version
codex app-server generate-json-schema --out schema-current
Get-FileHash -Algorithm SHA256 schema-current/codex_app_server_protocol.schemas.json
```

同一命令同时生成按方法拆分的文件，便于校验某一种请求，例如 `v2/TurnStartParams.json`。升级时以实际安装版本重新导出。需要研究实验性能力时，可另存带 `--experimental` 的版本。

上游为 [OpenAI Codex](https://github.com/openai/codex)，协议说明见 [App Server](https://developers.openai.com/codex/app-server/)。此目录随附上游 [LICENSE](LICENSE) 和 [NOTICE](NOTICE)。
