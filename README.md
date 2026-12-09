# 鬼抓人

一款供私人活动使用的城市任务赛。主持人在 Mac 建房，玩家用 iPhone 或 Android 加入。两队开赛后可以领卡、提交凭证、购买卡片并接收主持人公告。鬼队提交抓捕报告，由主持人核查。一条报告确认即判鬼队获胜。整局截止后先处理已有抓捕报告，其余情况按阵营总分结算，同分判平。

## 快速试玩

1. 部署并启动后端。三端填入同一个服务器地址，例如 `https://play.example.com`。
2. 在 macOS 主持端输入部署时的主持人口令，设置房名、时长和鬼的人数，创建房间。直接调用 API 时，建房传入 `rulesVersion: 2` 启用规则升级后的抓捕照片要求。
3. 两名或更多玩家用同一邀请码和不同昵称加入。裁判阵营独立于玩家名额。游戏开始后阵营公开，邀请码停止接收新玩家。
4. 主持人发布任务。玩家领取后填写文字凭证，也可附一张现场照片。审核通过后发放配置的积分或卡片，驳回后可在任务截止前重交。
5. 鬼队玩家选择仍在参赛的人队目标并上报，在 V2 房间附一张 JPEG 照片。倒计时结束后锁定积分，既有待审抓捕可继续核查。玩家退出后原有积分计入所属阵营。
6. 公网实测时，让两部手机关闭 Wi‑Fi，各自用移动网络连接后端，分别测一局抓捕终局和一局到点评分。

组织者在开场前约定活动边界、集合点和现场判定方式。任务与现场抓捕在对参与者开放的安全活动空间内进行。照片避免出现路人、车牌、证件或住址。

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

最新 Android 测试 APK、macOS 裁判端压缩包、Linux 服务端升级包和对应源码压缩包请在 GitHub 的 Releases 页面下载。各平台版本可能不同：Android 地图弱网修复为 0.2.5，macOS 与 Linux 当前发布包为 0.2.4。Android 安装包以项目测试证书签名，仅供本项目测试分发。

## V2 规则与接口

REST 前缀仍为 `/api/v1`，新增操作位于 `/rooms/{code}/v2`。`GET /api/v1/rooms/{code}` 返回含 `rulesVersion` 的视角快照，主持人快照另含每位玩家的持卡、已领取任务和限制领取任务。`/events` 通过 WSS 传递房间版本，客户端收到新版本后拉取快照。原有房间和旧接口可继续使用。JSON 写操作必带 `Idempotency-Key`，网络中断后的同一次重试保留请求内容和原键。完整请求和响应字段见 [OpenAPI](docs/openapi.yaml)。

- **任务与主持人权限**。配置内置任务或创建新任务，可设置标签、积分、奖励卡片、绝对截止时间或自发布起算的时长。主持人可以调整玩家资料、阵营、积分、任务领取或资格和卡片数量，调整时填写原因。整局到点或提前结束优先于尚未完成的任务计时与区域判定。
- **卡片与审核**。比赛中以个人积分购买有票卡片，候补需由主持人审核。统一审核入口支持任务凭证、抓捕和购买的草稿与提交，主持人可查看待审条目和分数记录。统一审核中，抓捕确认用 `confirm`，任务、购买和分数通过用 `approve`，驳回用 `reject`。
- **公告及附件**。公告可附照片、视频、普通文件、坐标位置或游戏红包。游戏红包可发积分或卡片，每位玩家在比赛中限领一次。公告位置是全房公开的地点，发送前确认坐标适合分享。
- **大附件**。主持人先以 Bearer 令牌上传原始文件字节至 `POST /api/v1/rooms/{code}/v2/media?kind=video&name=clip.mp4`，再把响应的 `id` 和 `kind` 放入公告的 `attachments`。单件上限 256 MiB（268,435,456 字节），每房最多 100 件且累计 1 GiB。上传本身单独创建对象。活跃房间成员携带令牌从 `GET /api/v1/rooms/{code}/v2/media/{id}` 下载已发布附件。未发布附件仅供主持人访问，超过 24 小时后由定时任务清理。

## 位置和凭证隐私

- **位置共享**。主持人可手动开关或预约时段，并选择所有玩家或指定名单。共享时段内，名单中已同意的玩家和主动加入的主持人每 5 秒更新位置，房间内两队都可查看。玩家开启自动共享后，入选时会自动加入，平时每 30 秒仅向主持人回传。玩家可跳过当前全场共享，也可随时完全撤回。退出、换队或结算后清除对应授权。Apple 端使用内建 Apple 地图，Android 使用应用内 OpenStreetMap 街道底图并标注来源。底图加载依赖网络或本机缓存，后台更新以设备授权和系统调度为准。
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

## 首版验收记录

- macOS 13+ 通用裁判包已通过签名校验。原生调试窗口连接本机后端，实测建房、实时更新和发布任务。Swift 联调还覆盖了照片、审核、计分、抓捕与离场。
- Android 12+ 签名测试包在 Android 15 模拟器安装和启动成功。调试构建连通本机后端，实测断开重启后恢复身份与文字草稿、系统选图并提交 JPEG、接收审核结果、报告抓人、在裁判确认后展示终局并清除草稿，以及离场。
- PostgreSQL 集成测试覆盖终局规则、并发去重、凭证清理和 50 人联机。源码包解压后以竞争检测重跑通过，样本中加入请求 P95 为 76 ms，开赛至收到实时通知 P95 为 13 ms。实测重启服务后恢复已有房间和凭证。
- 首版 Compose 和 Caddy 配置已校验，本机 HTTPS 与 WSS 反代可用。V2 的公网媒体上限、iOS 发布构建与 TestFlight、跨移动网络的双真机流程，以及系统推送送达需各自验收。

V2 本地后端已用真实 PostgreSQL 执行 `go test -race -v ./...`，通过原有及新增的十项测试。新增场景包括 V2 审核流程、区域连续覆盖、定位用途与撤回、私有区域样本不广播，现票与退款、红包领取，以及 201 MiB 流式上传和公告发布前后的访问权限。
