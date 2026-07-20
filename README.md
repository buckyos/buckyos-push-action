# Artifact Push Action

通过 SSH 将 GitHub Actions 构建产物发布为远端不可变目录的 Composite Action。

## 目标

- APP Workflow
  编译成功后，把指定构建结果按原有目录结构上传到调用方指定的跳板机。
- 调用方提供 Artifact 身份、待上传路径、SSH host、user、known_hosts 和私钥；SSH
  port 固定为 `22`，Artifact 根目录固定为 `/opt/artifacts`。
- 只有 `buckyos` GitHub Organization 下的仓库可以调用该 Action。
- Push 成功只表示 Artifact 已完整发布到目标主机，不执行后续部署或服务重启。
- 相同 `app-name + version + git-hash` 对应一个不可变目录。

## 运行环境

- 第一版以 GitHub Runner 和跳板机均为 Linux 为正式支持环境。
- Linux 到 Linux 时保留 Unix mode、修改时间和软链接本身。
- 在非 Linux Runner 上可以尝试运行，但不保证 Unix 权限和软链接语义；Windows
  ACL、macOS 扩展属性等平台专属元数据不属于契约。
- Linux Runner 需要 Bash、Git、GNU tar 和 OpenSSH client；非 Linux Runner
  至少需要兼容的 Bash、Git、tar 和 OpenSSH client。跳板机需要 Bash、GNU
  tar、`flock`、`install`、`mktemp` 和 `mv`。

## 职责边界

### 调用方 Workflow

- 负责编译和测试 APP；
- 提供版本、Artifact 路径、SSH host、user、known_hosts 和私钥；
- 如仓库名不是 APP 名，可显式提供 `app-name`；
- 如需发布不同于当前 checkout 的 Commit，可显式提供 `git-hash`。

### Artifact Push Action

- 校验调用仓库所有者、输入和固定策略；
- 从当前 Git checkout 推导缺省 APP 名和 Commit Hash；
- 通过 tar over SSH 传输文件，不压缩、不解包调用方提供的压缩包、不改写内容；
- 在跳板机隐藏临时目录中完成上传，再原子发布最终目录；
- 多输入、单文件和单软链接保留相对于 Runner workspace
  的路径结构；单目录输入直接发布目录内容；
- 不执行 Artifact 发布完成后的部署或服务管理。

## 输入

| input             | 必选 | 缺省值                                | 说明                                                                      |
| ----------------- | ---- | ------------------------------------- | ------------------------------------------------------------------------- |
| `host`            | 是   | 无                                    | Artifact 跳板机的 SSH hostname 或 IP。                                    |
| `user`            | 是   | 无                                    | Artifact 上传使用的 SSH 用户。                                            |
| `known-hosts`     | 是   | 无                                    | 已验证的 OpenSSH `known_hosts` 完整记录，必须包含 `host` 对应的主机公钥。 |
| `version`         | 是   | 无                                    | Artifact 版本；用作远端路径组件。                                         |
| `artifact-path`   | 是   | 无                                    | 每行一个 Runner workspace 相对路径；可以同时包含文件、目录和软链接。      |
| `ssh-private-key` | 是   | 无                                    | 用于登录跳板机的私钥；调用方必须通过 GitHub Secret 传入。                 |
| `app-name`        | 否   | 当前 `GITHUB_REPOSITORY` 的仓库名     | APP 名；仅在仓库名不是 APP 名时覆盖。                                     |
| `git-hash`        | 否   | 当前 checkout 的 `git rev-parse HEAD` | 完整 Git Commit SHA，支持 40 位或 64 位十六进制值。                       |

Composite Action 无法自行读取调用仓库的 Secret，所以连接信息必须显式作为 input
传入。Action 不输出或持久化 SSH 私钥，临时 key
文件在步骤结束时删除。`host`、`user`、`known-hosts` 和私钥应通过 Repository 或
Organization Secrets 提供，避免在仓库和日志中暴露基础设施信息。

### `artifact-path` 格式

GitHub Action input 是字符串而不是数组。多路径固定使用 YAML
多行字符串，每行一个路径：

```yaml
artifact-path: |
  a/b
  a/c.txt
  d
```

规则如下：

- 路径相对于 `github.workspace`；禁止绝对路径和任何 `..` 路径组件。
- 忽略空行；允许路径包含空格；不支持文件名本身包含换行符。
- 每个路径必须存在；顶层输入可以是文件、目录或软链接。
- 禁止通过中间软链接访问输入，例如 `link-to-outside/file`；可以直接上传
  `link-to-outside` 这个软链接本身。
- 完全重复的输入视为调用错误；父子路径同时出现时允许重复归档，最终内容不变。
- Action 不展开 glob。调用方必须传入确定路径，避免 shell
  和事件输入影响实际发布范围。
- 如果只有一个输入且该输入是实际目录而不是软链接，则不保留这个目录自身的路径层级，直接把目录内容放入最终
  SHA 目录。

## 路径映射

最终目录固定为：

```text
/opt/artifacts/<app-name>/<version>/<git-hash>/
```

每个输入保留相对于 Runner workspace 的完整相对路径。假设输入为：

```text
a/b
a/c.txt
d
```

最终分别落地为：

```text
/opt/artifacts/<app-name>/<version>/<git-hash>/a/b
/opt/artifacts/<app-name>/<version>/<git-hash>/a/c.txt
/opt/artifacts/<app-name>/<version>/<git-hash>/d
```

上述映射适用于多个输入。Action 还会保存所需父目录的 Unix mode，使示例中的 `a/`
不因只选择其部分子项而丢失原权限。

只有一个输入且该输入为实际目录时，目录内容直接成为最终 SHA 目录的内容。例如
workspace 中存在：

```text
a/b/c
a/b/d.txt
```

并且输入只有 `a/b`，最终结果为：

```text
/opt/artifacts/<app-name>/<version>/<git-hash>/c
/opt/artifacts/<app-name>/<version>/<git-hash>/d.txt
```

此时 `a/b` 本身不出现在最终路径中，其 Unix mode 和修改时间应用到最终 SHA
目录。隐藏文件也包含在内。单文件输入和单软链接输入不触发该规则，仍保留各自相对于
workspace 的完整路径。

目录输入递归包含其全部内容；文件原样成为文件；压缩包仍是压缩包；软链接保留链接文本且不展开链接目标。

## 元数据语义

Linux 到 Linux 时：

- 保留文件和目录的 Unix mode，包括可执行位；
- 保留文件、目录和软链接的修改时间；
- 保留软链接本身，不跟随链接复制目标；
- tar 可表达的硬链接关系一并保留。

以下内容不保证保留：

- Runner 上的 uid、gid、owner 和 group；远端文件归 `user` input 指定的 SSH
  用户所有；
- POSIX ACL、SELinux label、Linux capabilities 和其他扩展属性；
- 非 Linux 平台的权限、链接和扩展元数据。

## 输入校验

- Action 从 GitHub 上下文读取 `github.repository_owner`，其值必须严格为
  `buckyos`。该值不是 Action input，调用方不能通过 `with` 覆盖。
- `host` 只允许常规 DNS 名、IPv4 或 IPv6 literal 使用的 ASCII
  字母、数字、点、冒号、下划线和连字符，最长 253 个字符。
- `user` 必须符合受限的 SSH 用户名格式；`known-hosts` 必须能被 OpenSSH
  解析，并且至少包含一条与 `host` 匹配的记录。
- `app-name` 和 `version` 只允许 ASCII
  字母、数字、点、下划线和连字符，必须以字母或数字开头，长度不超过 128；`.` 和
  `..` 不允许作为完整值。
- `git-hash` 必须是 40 位或 64 位十六进制完整 Commit SHA，并统一转为小写。
- `artifact-path` 在传给 tar 前完成结构校验，不能逃逸 Runner workspace。
- 所有用户输入通过环境变量传给脚本，不直接插值到 composite Action 的 shell
  命令中。

## 上传与原子发布

1. 校验调用仓库所有者、输入、Action 引用和内置固定策略。
2. 在 Runner 临时目录写入权限为 `0600` 的 SSH key 和调用方提供的 known_hosts。
3. 跳板机创建 `/opt/artifacts/<app-name>/<version>/`
   和同目录下的唯一隐藏临时目录。
4. Runner 创建未压缩 tar 流：通常以 workspace
   为归档根目录；单目录输入以该目录为归档根目录。tar 流通过 SSH 直接交给远端 tar
   展开。
5. 远端 tar 使用 `--no-same-owner`，保留 Unix mode，但不采用 Runner 的 uid/gid。
6. 上传成功后，在版本目录的 `flock`
   排他锁内再次检查最终目录；若仍不存在，则用同文件系统 `mv` 原子发布。
7. 任一步骤失败时 Action
   失败，并尽力删除本次隐藏临时目录；最终目录不得提前出现。

最终目录已存在时固定成功，不覆盖、不删除、不比较内容，并跳过上传。Action
日志会明确说明目标已存在；输出
`upload-skipped=true`。该检查在创建临时目录前和原子发布锁内各执行一次，因此
Workflow
重跑和并发发布都具有相同的幂等语义。若目标路径存在但不是实际目录，例如文件或软链接，Action
仍然失败。

## SSH 连接与固定值

以下连接值由调用方显式传入：

- 跳板机 hostname/IP；
- SSH user；
- known_hosts 完整主机公钥记录；

以下策略值保存在 Action 自己的 `config.sh` 中，调用方不能传入或覆盖：

- SSH port 固定为 `22`；
- Artifact 根目录固定为 `/opt/artifacts`。

Action 强制启用 `StrictHostKeyChecking=yes`，不会在运行时调用
`ssh-keyscan`，也不会退化为 `accept-new`
或关闭主机校验。调用方负责通过可信通道预先核对主机公钥；Action
只验证记录格式、目标主机匹配关系和 SSH 握手结果。

## Action 引用与兼容性

调用方固定引用 `main`，始终使用仓库默认分支上的最新 Action：

```yaml
uses: buckyos/buckyos-push-action@main
```

Action 会拒绝非空且不是 `main` 的
`github.action_ref`。通过同一仓库的本地路径执行时 `github.action_ref`
为空，允许用于开发测试。

该策略有意选择“始终最新”而不是不可变 Commit SHA。旧 Commit、Tag
和历史输入契约均不提供兼容保证；`main` 上的破坏性变更可以直接影响调用方，因此
Action 合并前必须完成测试。

## 调用示例

```yaml
- name: Push artifact
  uses: buckyos/buckyos-push-action@main
  with:
    host: ${{ secrets.ARTIFACT_HOST }}
    user: ${{ secrets.ARTIFACT_USER }}
    known-hosts: ${{ secrets.ARTIFACT_KNOWN_HOSTS }}
    version: ${{ steps.version.outputs.value }}
    artifact-path: |
      dist/server
      dist/assets
      config/default.toml
    ssh-private-key: ${{ secrets.ARTIFACT_SSH_PRIVATE_KEY }}
```

如需覆盖 APP 名或 Commit：

```yaml
app-name: sn-service
git-hash: ${{ github.sha }}
```

## 输出

| output               | 说明                                                                        |
| -------------------- | --------------------------------------------------------------------------- |
| `artifact-directory` | 已发布的完整跳板机目录。                                                    |
| `git-hash`           | 本次使用的标准化完整 Commit SHA。                                           |
| `upload-skipped`     | `true` 表示最终目录已存在并跳过上传；`false` 表示本次完成了实际上传和发布。 |

## 安全要求

- Repository 或 Organization Secret 只授权给允许发布 Artifact 的仓库。
- 不在不可信 Fork Workflow 中提供部署私钥。
- Action 日志不打印私钥、known_hosts 内容或 tar 文件内容。
- Action 运行时拒绝 `github.repository_owner` 不是 `buckyos`
  的调用；公开代码仍可被他人复制或修改，因此真正的上传权限最终由 SSH
  私钥和服务器授权控制。
- host、user 和 known_hosts 是调用输入；port 和远端根目录不是调用输入。
- 最终目录不可变；发布失败只清理本次唯一临时目录。

参考：

- [GitHub composite Action metadata syntax](https://docs.github.com/en/actions/reference/workflows-and-actions/metadata-syntax)
- [GitHub Actions secure use reference](https://docs.github.com/en/actions/reference/security/secure-use)
