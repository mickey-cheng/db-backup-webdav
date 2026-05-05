# mysql-backup-webdav

基于 Docker 的 MySQL/MariaDB 自动备份工具，支持：

- `mysqldump` 备份并压缩为 `.sql.gz`
- 定时自动备份（Cron）
- WebDAV 上传（群晖 NAS 可用）
- 本地保留清理 + 远程保留清理
- 单库 / 多库 / 全库备份
- 自签 HTTPS 证书开关
- 启动自检（数据库/WebDAV/目录权限）
- 备份压缩完整性校验（`gzip -t`）
- 可选日志落盘与轮转

## 文件结构

```text
mysql-backup-webdav/
├─ Dockerfile
├─ docker-compose.yml
├─ backup.sh
├─ .env.example
├─ README.md
└─ backups/
```

## 快速开始

1. 复制配置：

```bash
cp .env.example .env
```

2. 按 `.env` 注释填写参数（先填数据库和 WebDAV）。

3. 一键构建并启动：

```bash
docker compose up -d --build
```

4. 手动执行一次备份（建议首次执行）：

```bash
docker compose exec mysql-backup-webdav bash /app/backup.sh run
```

5. 查看日志：

```bash
docker compose logs -f --tail=200
```

## 关键配置说明

详细注释见 `.env.example`，这里仅列常用项：

- `DB_MODE=single|list|all`
- `DB_NAME`：单库模式
- `DB_NAMES`：多库模式（逗号分隔）
- `BACKUP_SCHEDULE`：如 `0 3 * * *`
- `RETENTION_DAYS`：本地保留天数
- `REMOTE_RETENTION_DAYS`：远程保留天数（`0` 表示不清理远程）
- `WEBDAV_ALLOW_INSECURE=true|false`：自签证书开关
- `STARTUP_SELF_CHECK=true|false`：容器启动自检
- `LOG_TO_FILE=true|false`：日志是否写入文件
- `LOG_FILE_PATH`：日志文件路径（默认 `/backups/backup.log`）
- `LOG_MAX_SIZE_MB` / `LOG_MAX_FILES`：日志轮转策略

## WebDAV 地址填写规则

- 建议：`WEBDAV_URL` 不带末尾 `/`
- `WEBDAV_PATH` 建议以 `/` 开头
- 程序会自动拼接：

```text
最终地址 = WEBDAV_URL + WEBDAV_PATH + /备份文件名
```

示例：

```env
WEBDAV_URL=https://192.168.1.100:5006
WEBDAV_PATH=/db-backup/mysql
```

结果：

```text
https://192.168.1.100:5006/db-backup/mysql/appdb_20260505_030000.sql.gz
```

## 备份命名规则

- 单库/多库：`数据库名_YYYYMMDD_HHMMSS.sql.gz`
- 全库：`all_databases_YYYYMMDD_HHMMSS.sql.gz`

## 清理策略

- 本地：清理 `backups/` 里超过 `RETENTION_DAYS` 的备份
- 远程：清理 `WEBDAV_PATH` 下超过 `REMOTE_RETENTION_DAYS` 的 `.sql.gz`
- 远程清理依据文件名时间戳（`_YYYYMMDD_HHMMSS.sql.gz`）

## 网络说明（1Panel）

`docker-compose.yml` 默认使用外部网络：

- `1panel-network`（`external: true`）

请确保该网络已存在。

## 常见问题

1. `permission denied` 执行脚本失败  
当前已统一用 `bash /app/backup.sh` 执行，不依赖可执行位。

2. 群晖自签证书上传失败  
设置：

```env
WEBDAV_ALLOW_INSECURE=true
```

3. 大库备份/上传超时  
调大这些参数：

```env
DUMP_TIMEOUT_SECONDS=21600
CURL_CONNECT_TIMEOUT_SECONDS=30
CURL_MAX_TIME_SECONDS=21600
CURL_RETRY_COUNT=5
CURL_RETRY_DELAY_SECONDS=10
```

4. 想保留文件日志  
配置：
```env
LOG_TO_FILE=true
LOG_FILE_PATH=/backups/backup.log
LOG_MAX_SIZE_MB=10
LOG_MAX_FILES=5
```
