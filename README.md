# 鬼抓人

**[下载 0.3.1](https://github.com/skyteam731/ghost-tag/releases/tag/v0.3.1)** · [活动预设与批量审核](docs/RELEASE-0.3.1.md) · [共享、回看和赛报](docs/native-location.md) · [接口](docs/openapi.yaml)

0.3.1 支持跨局复用任务、卡片与比赛计划，新增「街区接力」预设和最多 50 条任务的批量审核。Mac 主持台可以按比赛用时编排任务、位置共享和定时提醒。赛前先排时间，开赛后仍能修改未来事件。手机赛况页显示下一组安排和倒计时，点开可看完整计划及主持人公开的题面。

一款供私人活动使用的城市任务赛。主持人在 Mac 建房，玩家用 iPhone 或 Android 加入。两队开赛后可以领卡、提交凭证、购买卡片并接收主持人公告。鬼队提交抓捕报告，由主持人核查。一条报告确认即判鬼队获胜。整局截止后先处理已有抓捕报告，其余情况按阵营总分结算，同分判平。

## 快速试玩

1. 按[服务端部署](#服务端部署docker-compose)启动后端，并准备服务器 HTTPS 地址和主持密钥。
2. 下载并安装[客户端](#客户端安装与使用)。主持端和玩家端填写同一个服务器 HTTPS 地址。
3. 主持人在 Mac 创建房间并把六位邀请码发给玩家。玩家输入邀请码和昵称入场。
4. 主持人可先在「比赛计划」添加放题、位置共享或定时提醒。开赛后玩家按任务卡提交文字凭证，照片可选。主持人审核后发放分数或卡片。
5. 鬼队可上报抓捕。主持人确认任意一条抓捕后比赛立即结束，鬼队获胜。无人被抓时到点比较两队总分，同分平局。

组织者在开场前约定活动边界、集合点和现场判定方式。任务与现场抓捕在对参与者开放的安全活动空间内进行。照片避免出现路人、车牌、证件或住址。

## 服务端部署（Docker Compose）

以下步骤适合新装 Linux 主机。需要一台能被玩家手机访问的服务器、Docker Engine 与 Docker Compose v2、一个解析到该服务器的域名，以及开放的 TCP 80/443 端口。不要将 PostgreSQL 端口直接暴露到公网。Caddy 会自动申请和续期 HTTPS 证书，因此域名 DNS 和公网 80/443 必须先可用。

### 1. 获取源码并配置密钥

在服务器安装 Git、Docker Engine 和 Compose 插件，然后运行：

```sh
git clone https://github.com/skyteam731/ghost-tag.git
cd ghost-tag
cp deploy/env.example .env
```

编辑 `.env`：`GHOST_DOMAIN` 填纯域名（不要写 `https://`），另外三项分别生成**不同**的随机值：

```sh
openssl rand -hex 32   # 将输出填入 POSTGRES_PASSWORD
openssl rand -hex 32   # 将另一份输出填入 GM_SECRET
openssl rand -hex 32   # 将第三份输出填入 PLAYER_TOKEN_SECRET
chmod 600 .env
```

`GM_SECRET` 是主持人最高权限口令，只交给可信主持人；不要提交 `.env`、把口令发在群聊或写进客户端源码。`.env` 已在 `.gitignore` 中排除。

### 2. 启动并检查

```sh
docker compose config --quiet
docker compose up --build -d
docker compose ps
docker compose logs --tail=100 api proxy
curl --fail https://你的域名/healthz
```

健康接口成功时返回 `{"ok":true}`。玩家端的服务器地址填写 `https://你的域名`。反向代理同时转发 REST 和 WSS 实时连接；PostgreSQL 只在 Compose 内网可访问。

### 3. 更新、备份和停止

更新源码并重建服务：

```sh
git pull --ff-only
docker compose up --build -d
docker compose logs --tail=100 api
```

备份数据库：

```sh
docker compose exec -T db pg_dump -U ghosttag ghosttag > ghosttag-$(date +%F).sql
```

请将数据库备份保存到服务器以外的安全位置并定期做恢复演练。普通重启、更新使用 `docker compose down` 或 `docker compose up`；**不要随意运行 `docker compose down -v`**，它会删除数据库和 Caddy 的持久卷。

项目提供的 `GhostTag-Linux-0.3.1.tar.gz` 和 `apply-host-upgrade.sh` 是既有 systemd/Nginx 安装的专用升级包，并非通用新装脚本。新服务器优先使用上面的 Compose 部署方式。超过 200 MiB 的公告附件还要确认 CDN、云防火墙或额外反向代理没有更低的请求体限制；应用单文件上限为 256 MiB。

## 客户端安装与使用

请将服务端、主持台和玩家端一起升级到 [0.3.1](https://github.com/skyteam731/ghost-tag/releases/tag/v0.3.1)。旧玩家端仍能收到发布后的任务，但无法提前查看计划。

| 平台 | 当前附件 | 安装与启动 |
| --- | --- | --- |
| macOS 主持端 | `GhostTagGM-0.3.1-universal.zip` | 解压并打开 `GhostTagGM.app`。若系统拦截未公证测试包，在 Finder 中按住 Control 点击应用并选择“打开”。 |
| Android 玩家端 | `GhostTag-Android-0.3.1.apk` | 下载 APK 后按 Android 提示允许本次安装来源，完成安装并打开。它以项目测试证书签名，用于测试分发。 |
| iPhone 玩家端 | `GhostTagPlayer-0.3.1-iOS-Simulator.zip`，限模拟器 | 用 Xcode 16 或更新版本打开 `apple/iOS/GhostTagPlayer.xcodeproj`，选择 `GhostTagPlayer` scheme、设置自己的 Apple Developer 签名团队后构建到设备。 |

主持人开房时输入 HTTPS 服务器地址和部署时配置的 `GM_SECRET`，创建房间，设置时长与鬼的数量。把六位邀请码和 HTTPS 地址提供给玩家。主持端可发布任务和公告、审核任务/抓捕/卡片申请、管理玩家、位置共享并控制比赛。主持密钥不要交给玩家。

玩家入场时选择服务器地址，输入邀请码和昵称；同一房间每位玩家使用不同昵称。开赛后阵营公开。玩家可以查看待办和公告、领取任务、提交文字凭证（照片按任务要求选择）、购买可售卡片、查看赛况及队友。需要参与位置共享时，按系统提示授予定位权限；玩家可查看并撤回共享状态。

结算时，确认抓捕会立即判鬼队获胜。比赛到时或主持人提前结束时，先处理截止前受理的抓捕报告；没有成立的抓捕后按双方总分结算，同分平局。

Apple 客户端使用 Apple 地图；Android 底图使用 OpenStreetMap 在线瓦片。首次查看某一区域需要网络；中国大陆网络下 OSM 瓦片可能不可达，已浏览区域可能从本机缓存显示。位置共享和后台更新还受系统权限、电量策略及网络状态影响。

## 试玩开局与提示卡

开局后，赛况页会优先推荐剩余时间内可完成的任务。可修改的凭证、已领取的任务优先，玩家也能自行选题。已提交的任务显示为「已送审」，可打开审核进度，也可开始下一项任务。主持台各比赛页面与审核窗口均显示比赛状态、倒计时和待审数量，并可暂停或继续。

可在独立测试房试一轮提示卡：

1. 主持人在「卡牌」选择「提示券」预设，也可创建一张效果为「解锁任务提示」的卡。试玩时可设为 0 分或给玩家发放一张，说明正式赛的购卡会影响队伍分数。
2. 新建并发布一张预计用时 3 分钟的文字谜题，例如「2、5、11、23，下一项是什么？写出规律」。在「任务提示」填写「先比较相邻两项之间的差，再看差值怎样变化」。
3. 玩家从赛况领取任务，进入详情后确认使用提示券。此操作消耗一张卡，使用时不另扣分。玩家在自己的任务详情看到提示，其他玩家仍需各自用卡。提示读完后提交凭证，主持人可在审核窗口处理。

提示卡功能需要更新后的服务端与客户端。预计用时是展示信息，实际截止仍使用已有任务计时规则。

## macOS 模拟玩家

使用 Python 3 创建和退出测试玩家，不需要安装第三方包。脚本只记录自己创建的玩家，令牌保存在 `tools/.mock-players/players.json`，目录权限为 `700`，文件权限为 `600`。脚本会在请求入场前检查凭证库是否可写。

直接双击 `tools/模拟玩家管理.command` 可以打开管理菜单。菜单支持输入房间码加入、查看已登记玩家和让指定玩家退出。首次双击时如果 macOS 提示确认打开，请选择“打开”。

```sh
./tools/mock_players.py create --room ABC123 --count 2
./tools/mock_players.py list
./tools/mock_players.py delete --room ABC123
```

单人自定义昵称可加 `--nickname 测试甲`。删除前会列出本机脚本登记的目标并要求输入 `yes`，也可指定 `--nickname 测试甲` 限定到一人。服务端“退出”会保留玩家历史积分和比赛记录，脚本只删除模拟账号令牌，不物理删除赛绩。


## 下载构建

0.3.1 测试包附带 `SHA256SUMS`。在解压前进入下载目录，运行 `shasum -a 256 -c SHA256SUMS` 可以核对整套文件。Android 安装包以项目测试证书签名，仅供本项目测试分发。

## V2 规则与接口

REST 前缀仍为 `/api/v1`，新增操作位于 `/rooms/{code}/v2`。`GET /api/v1/rooms/{code}` 返回含 `rulesVersion` 的视角快照，主持人快照另含每位玩家的持卡、已领取任务和限制领取任务。`/events` 通过 WSS 传递房间版本，客户端收到新版本后拉取快照。原有房间和旧接口可继续使用。JSON 写操作必带 `Idempotency-Key`，网络中断后的同一次重试保留请求内容和原键。完整请求和响应字段见 [OpenAPI](docs/openapi.yaml)。

- **任务与主持人权限**。配置内置任务或创建新任务，可设置标签、积分、奖励卡片、绝对截止时间或自发布起算的时长。主持人可以调整玩家资料、阵营、积分、任务领取或资格和卡片数量，调整时填写原因。整局到点或提前结束优先于尚未完成的任务计时与区域判定。
- **卡片与审核**。比赛中以个人积分购买有票卡片，候补需由主持人审核。统一审核入口支持任务凭证、抓捕、购买和手动卡核验的草稿与提交，主持人可查看待审条目和分数记录。统一审核中，抓捕确认用 `confirm`，任务、购买、核销和分数通过用 `approve`，驳回用 `reject`。
- **公告及附件**。公告可附照片、视频、普通文件、坐标位置或游戏红包。游戏红包可发积分或卡片，每位玩家在比赛中限领一次。公告位置是全房公开的地点，发送前确认坐标适合分享。
- **大附件**。主持人先以 Bearer 令牌上传原始文件字节至 `POST /api/v1/rooms/{code}/v2/media?kind=video&name=clip.mp4`，再把响应的 `id` 和 `kind` 放入公告的 `attachments`。单件上限 256 MiB（268,435,456 字节），每房最多 100 件且累计 1 GiB。上传本身单独创建对象。活跃房间成员携带令牌从 `GET /api/v1/rooms/{code}/v2/media/{id}` 下载已发布附件。未发布附件仅供主持人访问，超过 24 小时后由定时任务清理。

## 位置和凭证隐私

- **位置共享**由主持人赛前选择全场可看或参与者互见。比赛中锁定观看与回看规则。时刻表使用比赛用时，暂停停采。实时点约 5 秒更新，未加入且开启自动定位时约 30 秒仅向主持人回传。实际更新受设备授权和系统调度影响。
- **按轮回看**须由主持人赛前开启，并经每位参与者每轮另行同意。只保留每轮最后一个获准的公开点，停表结算后 24 小时清理。个人赛报密钥没有地图权限。详见[位置共享与赛报说明](docs/native-location.md)。
- **区域判定**。主持人可为有截止时间的任务配置区域限制。符合资格、领取后未完成的玩家可按活动规则进入该限制。区域定位单独主动授权，坐标仅用于计算是否越界。普通区域样本既不进入共享地图，也不触发全房版本事件。服务端接受 0 至 20 秒内的区域样本，超过 20 秒的采样间隔会打断连续覆盖。使用精度误差与额外边界缓冲后，持续越界超过 30 秒才触发设置的游戏效果。定位权限不足、无有效 GPS 或覆盖中断时，区域判定结束后可标为 `unverified`。区域判定结束或玩家撤回授权后清理对应采样状态。
- **私有凭证**。草稿仅本人可读，提交后的任务和抓捕照片仅提交者及主持人可读取。服务端将凭证 JPEG 重新编码以移除原始元数据。最终结算后删除任务和抓捕的文字凭证与图片，保留结果、积分和审核简注。公告附件由主持人发布并独立保留，备份权限与保留期由部署者管理。

## 公网部署

需要能从参加者移动网络访问的测试域名、一台 Docker 主机，以及 Compose。将域名 DNS 指向主机，允许外部 TCP 80 和 443。只有反向代理对外监听。 [Docker Compose](https://docs.docker.com/compose/) · [Caddy 自动 HTTPS](https://caddyserver.com/docs/automatic-https)

将 `deploy/env.example` 复制为仓库根目录的 `.env`，填入 `GHOST_DOMAIN`。分别用 `openssl rand -hex 32` 生成三份独立的值，写入 `POSTGRES_PASSWORD`、`GM_SECRET` 和 `PLAYER_TOKEN_SECRET`。保管 `.env`，只将 `GM_SECRET` 单独交给裁判。跨重启保持两个应用密钥一致。

```sh
chmod 600 .env
docker compose config --quiet
docker compose up --build -d
curl --fail https://play.example.com/healthz
docker compose logs --tail=50 api proxy
```

应用服务和 PostgreSQL 数据位于独立容器。版本更新时保留数据库和 TLS 卷，使用 `docker compose up --build -d` 重新启动。一个本版本后端实例负责实时广播。健康检查应返回 `{"ok":true}`。恢复测试在独立数据库或独立卷上运行。

`deploy/Caddyfile` 的代理规则适用于流式媒体，256 MiB 上限由 Go 服务实施。如果使用 Nginx，在现有 HTTPS `server` 中为 `/api/v1/rooms/{code}/v2/media` 及其下载路径设置媒体规则。通用房间前缀应允许 Nginx 匹配媒体正则，并保持现有 WSS 升级请求头。保留普通 API 的 3 MiB 限制。

```nginx
client_max_body_size 3m;
proxy_http_version 1.1;

location ~ "^/api/v1/rooms/[A-Za-z0-9]{6}/v2/media(?:/|$)" {
    client_max_body_size 256m;
    client_body_timeout 90s;
    proxy_request_buffering off;
    proxy_buffering off;
    proxy_read_timeout 180s;
    proxy_send_timeout 90s;
    proxy_pass http://127.0.0.1:8791;
}

location /api/v1/rooms/ {
    proxy_pass http://127.0.0.1:8791;
}
```

已有 Ubuntu systemd 与 Nginx 部署可用发行包中的主机升级脚本，脚本会保留原二进制和虚拟主机配置并在健康检查失败时尝试回滚。

代理配置通过语法检查后，分别经 HTTPS 验证媒体上传、同房间认证下载及 WSS 事件。若前面还有 CDN 或网关，也需核对其请求体大小和流式传输限制。[Nginx 请求体配置](https://nginx.org/en/docs/http/ngx_http_core_module.html#client_max_body_size) · [Nginx 反向代理配置](https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_request_buffering)

## 实时更新与移动端推送

在线更新通过 WSS 触发。连接重建或应用重新进入前台后读取最新快照。对网络正常且客户端仍可执行的场景，0 至 20 秒是连接不可用时的回退目标，后台冻结、网络中断和系统级推送送达均受设备与平台调度影响。两部真机跨移动网络的端到端延迟还需实测。离线地图包仍需选定城市覆盖和可分发的底图数据。

系统远程推送待接入设备注册、服务端发送及发布签名。部署前需准备下列平台配置。

- **iOS**。Apple Developer 团队、已启用 Push Notifications 的 App ID `com.zephyracle.ghosttag.player`、匹配的证书和 provisioning profile，以及签名中匹配 APNs 环境的 `aps-environment` entitlement。服务端需要 APNs `.p8` 签名密钥、Key ID、Team ID、对应 Bundle ID 和 Sandbox 或 Production 环境。签名后的客户端须注册并把当前 APNs 设备令牌交给服务端。iOS 会自主安排后台通知的交付。[APNs 应用注册](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns) · [APNs 服务端认证](https://developer.apple.com/documentation/UserNotifications/establishing-a-token-based-connection-to-apns) · [iOS 后台通知](https://developer.apple.com/documentation/UserNotifications/pushing-background-updates-to-your-app)
- **Android**。启用 Firebase Cloud Messaging 的 Firebase 项目、与正式包 `com.ghosttag.client` 匹配的 `google-services.json`，如需测试 `.debug` 构建则还要注册 `com.ghosttag.client.debug`。服务端需要 Firebase 项目 ID 和获准发送 FCM HTTP v1 的服务账号或工作负载身份。客户端须注册、更新 FCM 设备令牌，并在 Android 13 及以上取得通知权限。FCM 需兼容的 Google Play 服务，未预装该服务的设备应单独验证其厂商推送渠道。[Firebase 应用配置](https://firebase.google.com/docs/android/google-services-plugin-and-file) · [FCM Android 客户端](https://firebase.google.com/docs/cloud-messaging/android/get-started) · [FCM HTTP v1](https://firebase.google.com/docs/cloud-messaging/send/v1-api)

推送签名密钥和服务账号凭证放在服务端密钥存储中。通知只携带必要的事件标识。照片、坐标与审核详情仍通过认证接口读取。

## 开发与构建

项目演进见[分阶段路线图](docs/roadmap.md)、[源码基线](docs/audit/current-state.md)与[验收记录](docs/audit/validation.md)。

- 后端位于 `server/`，API 契约在 [docs/openapi.yaml](docs/openapi.yaml)。题库在 `server/catalog.json`。
- Apple 源码位于 `apple/`。macOS 最低版本 13，iOS 最低版本 16。构建和打开工程的命令见 [Apple 客户端说明](apple/README.md)。iOS 真机和 TestFlight 需要完整 Xcode 与 Apple Developer 团队签名。
- Android 源码位于 `android/`，最低 Android 12。安装 Android SDK 35 与 JDK 17 后，在该目录运行 `./gradlew assembleDebug`。发布构建用 `./gradlew assembleRelease` 生成待签名 APK。交付的签名测试 APK 使用正式包名，连接 HTTPS 后端。
- 本地后端默认监听 `127.0.0.1:8080`。真机跨网络统一用 HTTPS。HTTP 仅用于本机或模拟器开发。

```sh
cd server
export DATABASE_URL='postgres://ghost:local-password@127.0.0.1:5432/ghosttag?sslmode=disable'
export GM_SECRET="$(openssl rand -hex 32)"
export PLAYER_TOKEN_SECRET="$(openssl rand -hex 32)"
go run .
```

运行后端验收测试时使用专用测试数据库。测试会在该库建立并清理临时 schema，需要相应权限。

```sh
export TEST_DATABASE_URL='postgres://ghost:local-password@127.0.0.1:5432/ghosttag_test?sslmode=disable'
go test -race -v ./...
```

应用基于本地已保存的文字草稿处理断网，网络恢复后可手动提交。应用回到前台或实时连接重建时重新读取房间快照。已受理的提交和审核以服务端状态为准。

在有完整 Xcode 的 Mac 上，从仓库根目录执行 `bash apple/test-logic.sh` 可运行主持台计划与手机操作逻辑测试。在隔离测试数据库中，进入 `server` 后执行下面的命令可验证同一来源地址的 50 位玩家和 1 位主持人。该测试约需 45 秒。

```sh
GHOSTTAG_SHARED_NETWORK_LOAD=1 GHOSTTAG_SHARED_NETWORK_STRICT=1 go test -count=1 -run '^TestSharedNetworkLocationLoad$' -v .
```

## 首版验收记录

- macOS 13+ 通用裁判包已通过签名校验。原生调试窗口连接本机后端，实测建房、实时更新和发布任务。Swift 联调还覆盖了照片、审核、计分、抓捕与离场。
- Android 12+ 签名测试包在 Android 15 模拟器安装和启动成功。调试构建连通本机后端，实测断开重启后恢复身份与文字草稿、系统选图并提交 JPEG、接收审核结果、报告抓人、在裁判确认后展示终局并清除草稿，以及离场。
- PostgreSQL 集成测试覆盖终局规则、并发去重、凭证清理和 50 人联机。源码包解压后以竞争检测重跑通过，样本中加入请求 P95 为 76 ms，开赛至收到实时通知 P95 为 13 ms。实测重启服务后恢复已有房间和凭证。
- 首版 Compose 和 Caddy 配置已校验，本机 HTTPS 与 WSS 反代可用。V2 的公网媒体上限、iOS 发布构建与 TestFlight、跨移动网络的双真机流程，以及系统推送送达需各自验收。

V2 本地后端已用真实 PostgreSQL 执行 `go test -race -v ./...`，通过原有及新增的十项测试。新增场景包括 V2 审核流程、区域连续覆盖、定位用途与撤回、私有区域样本不广播，现票与退款、红包领取，以及 201 MiB 流式上传和公告发布前后的访问权限。
