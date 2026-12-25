#!/bin/bash

# depsmanager.sh
# MacWave 🌊 通用安装核心：定位下载文件、SHA256 校验、解压、落盘、创建软链接、
# 写入 _DEPS、依赖标记文件管理。
# 由 pkg/pkginstaller.sh 与 surfboard/depsinstaller.sh source 使用，不单独执行。
#
# 传入的长字符串（由 Python 侧拼接，\n 分隔）：
#   第 1 行 名称（软件包名 / 依赖引用名）
#   第 2 行 版本号
#   第 3 行 SHA256（可为空）
#   第 4 行 安装目标目录（绝对路径）
#   第 5 行 PREFIX（绝对路径）
#   第 6 行 可执行文件名
#   第 7 行 依赖者信息（可选，形如 pkg:machox@1.0 / dep:openssl@3.0.15）
#   第 8 行 下载到的原文件名

set -e

# -------------------- 颜色定义 --------------------

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
YELLOW='\033[33m'
RESET='\033[0m'

# -------------------- 引入标记文件管理 --------------------

MANAGER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAGGER_SCRIPT="$(dirname "$MANAGER_DIR")/pkg/tagger.py"
# 调用方（pkginstaller.py / depsinstaller.py）用 MW_PYTHON 传进 sys.executable，
# 保证用自带解释器；直接调脚本时退回 PATH 上的 python3（tagger.py 只用标准库）。
MW_PYTHON="${MW_PYTHON:-python3}"

if [[ ! -f "$TAGGER_SCRIPT" ]]; then
    echo -e "${RED_BOLD}🌊 Error: pkg/tagger.py not found.${RESET}"
    exit 1
fi

mw_tagger() {
    "$MW_PYTHON" "$TAGGER_SCRIPT" "$@"
}

# -------------------- 全局变量 --------------------

MW_NAME=""
MW_VERSION=""
MW_SHA256=""
MW_TARGET_DIR=""
MW_PREFIX=""
MW_BIN_NAME=""
MW_DEPENDER=""
MW_RELATIVE_DIR=""
MW_LINK_PATH=""
MW_ORIGINAL_NAME=""
MW_INSTALL_MODE="binary"
MW_SUDO="0"
MW_LINK_SUBDIR="bin"
MW_SUDO_MARKER=".needs_sudo"

# -------------------- 拆解长字符串 --------------------

mw_parse_info() {
    local input_str="$1"

    if [[ -z "$input_str" ]]; then
        echo -e "${RED_BOLD}🌊 Error: No input received.${RESET}"
        exit 1
    fi

    local lines=()
    while IFS= read -r line; do
        lines+=("$line")
    done <<< "$input_str"

    MW_NAME="${lines[0]}"
    MW_VERSION="${lines[1]}"
    MW_SHA256="${lines[2]}"
    MW_TARGET_DIR="${lines[3]}"
    MW_PREFIX="${lines[4]}"
    MW_BIN_NAME="${lines[5]}"
    MW_DEPENDER="${lines[6]}"
    MW_ORIGINAL_NAME="${lines[7]}"
    # 第 9 行是安装形态，缺省即普通软件包（只取一个可执行文件），
    # 老索引与老调用方不写这一行也照旧工作。
    MW_INSTALL_MODE="${lines[8]:-binary}"
    # 第 10 行是 sudo 声明：1 = 链接进 sbin/（不进普通用户 PATH 的默认位置）；
    # 缺省 0，老索引与依赖安装都照旧进 bin/。
    MW_SUDO="${lines[9]:-0}"

    if [[ -z "$MW_NAME" || -z "$MW_VERSION" || -z "$MW_TARGET_DIR" || -z "$MW_PREFIX" || -z "$MW_BIN_NAME" ]]; then
        echo -e "${RED_BOLD}🌊 Error: Incomplete install info.${RESET}"
        exit 1
    fi

    case "$MW_INSTALL_MODE" in
        binary|tree) ;;
        *)
            echo -e "${RED_BOLD}🌊 Error: Unknown install mode '$MW_INSTALL_MODE'.${RESET}" >&2
            exit 1
            ;;
    esac

    case "$MW_SUDO" in
        0|1) ;;
        *)
            echo -e "${RED_BOLD}🌊 Error: Unknown sudo flag '$MW_SUDO'.${RESET}" >&2
            exit 1
            ;;
    esac
}

# -------------------- 原文件与校验 --------------------

mw_locate_original_file() {
    # 在下载临时目录里定位本次下载的原文件。
    # 传入原文件名时精确匹配，避免残留文件被误用；
    # 未传时退回“第一个非 .partial 文件”。
    local download_tmp="$1"
    local expected_name="$2"
    local found=""

    if [[ -n "$expected_name" ]]; then
        if [[ -f "$download_tmp/$expected_name" ]]; then
            echo "$download_tmp/$expected_name"
            return 0
        fi
        echo -e "${RED_BOLD}🌊 Error: Download file not found: $download_tmp/$expected_name${RESET}"
        exit 1
    fi

    for f in "$download_tmp"/*; do
        if [[ -f "$f" && "$f" != *.partial ]]; then
            found="$f"
            break
        fi
    done

    if [[ -z "$found" ]]; then
        echo -e "${RED_BOLD}🌊 Error: Download file not found in $download_tmp.${RESET}"
        exit 1
    fi

    echo "$found"
}

mw_verify_sha256() {
    local original_file="$1"
    local expected_sha256="$2"

    # 回退到上游的那一份（镜像上没有这个版本）与索引里的 sha256 不是同一份字节：
    # 服务端重打包过。Python 那一层已经问过用户、拿到同意后才设这个变量，
    # 所以这里只负责把「这次没有校验」说得足够响，不要让它变成静默降级。
    # 依赖安装不会带这个变量（它只设在包的子进程环境里）。
    if [[ "${MW_UNVERIFIED_PAYLOAD:-0}" == "1" ]]; then
        local actual_unverified
        actual_unverified=$(shasum -a 256 "$original_file" | awk '{print $1}')
        echo -e "${YELLOW}🌊 Warning: checksum NOT verified — this payload came from the upstream release,${RESET}"
        echo -e "${YELLOW}🌊          not from the mirror, so it differs from the index value.${RESET}"
        echo -e "${YELLOW}🌊          Got: $actual_unverified${RESET}"
        echo -e "${YELLOW}🌊          Index: $expected_sha256${RESET}"
        return 0
    fi

    # 没有校验值就必须拒绝安装，不能只警告后放行：索引记录本身就是信任的起点，
    # 少了 sha256 就等于允许任何人往索引里塞一个包、或替换下载内容而无人察觉。
    # HTTPS 只保证传输过程没被中间人改写，不保证产物与索引一致。
    if [[ -z "$expected_sha256" ]]; then
        echo -e "${RED_BOLD}🌊 Error: No SHA256 checksum in the package data; refusing to install.${RESET}"
        echo -e "${RED_BOLD}🌊 Without it the download cannot be verified.${RESET}"
        echo -e "${RED_BOLD}🌊 This is a data defect; please report it to the administrator.${RESET}"
        exit 1
    fi

    if [[ ! "$expected_sha256" =~ ^[0-9a-f]{64}$ ]]; then
        echo -e "${RED_BOLD}🌊 Error: Malformed SHA256 checksum in the package data; refusing to install.${RESET}"
        echo -e "${RED_BOLD}🌊 Expected 64 lowercase hexadecimal characters.${RESET}"
        exit 1
    fi

    echo "🌊 Verifying SHA256..."
    local actual_sha256
    actual_sha256=$(shasum -a 256 "$original_file" | awk '{print $1}')

    if [[ "$actual_sha256" != "$expected_sha256" ]]; then
        echo -e "${RED_BOLD}🌊 Error: SHA256 verification failed. Removing corrupted file.${RESET}"
        echo -e "${RED_BOLD}🌊 Actual:   $actual_sha256${RESET}"
        echo -e "${GREEN}🌊 Expected: $expected_sha256${RESET}"
        rm -f "$original_file"
        exit 1
    fi

    echo -e "${GREEN}🌊 SHA256 verification passed!${RESET}"
}

# -------------------- 解压与落盘 --------------------

mw_looks_like_program() {
    # 这个文件像不像一个能直接跑的东西：Mach-O（含瘦/胖）、ELF，或者带 shebang
    # 的脚本。只看头几个字节 —— 够用来在「产物里有好几个文件、没有一个是
    # bin_name」时挑出真正那个程序，胜过按 find 的顺序瞎猜。
    local file="$1"
    local magic
    magic=$(head -c 4 "$file" 2>/dev/null | od -An -tx1 | tr -d ' \n')
    case "$magic" in
        cffaedfe|cefaedfe|cafebabe|bebafeca|7f454c46) return 0 ;;
    esac
    [[ "$(head -c 2 "$file" 2>/dev/null)" == '#!' ]]
}

mw_extract_binary() {
    # 解压压缩包并输出二进制文件路径（提示信息走 stderr，避免污染返回值）
    local original_file="$1"
    local extract_dir="$2"
    local unzip_script="$3"
    local bin_name="$4"

    case "$original_file" in
        *.zip|*.tar.gz|*.tgz|*.tar.bz2|*.tbz2|*.tar.xz|*.txz|*.tar|*.gz|*.bz2|*.xz|*.conda)
            mkdir -p "$extract_dir"

            # 解压脚本的输出全部转 stderr，保证本函数的 stdout 只有二进制路径
            if ! /bin/bash "$unzip_script" "$original_file" "$extract_dir" >&2; then
                echo -e "${RED_BOLD}🌊 Error: Extraction failed.${RESET}" >&2
                rm -rf "$extract_dir"
                exit 1
            fi

            # 候选只算**真文件**：重打包留下的 _RELOCATED（内容就是 `@loader_path`
            # 一行）、macOS 的 ._xxx、.DS_Store 都不是程序。以前它们也算在内，
            # 于是「只有一个程序 + 一个标记」的产物也被当成「有多个文件」。
            local -a candidates=()
            local candidate
            while IFS= read -r candidate; do
                candidates+=("$candidate")
            done < <(find "$extract_dir" -type f \
                ! -name '_RELOCATED' ! -name '._*' ! -name '.DS_Store')

            if [[ ${#candidates[@]} -eq 0 ]]; then
                echo -e "${RED_BOLD}🌊 Error: No usable binary found after extraction.${RESET}" >&2
                rm -rf "$extract_dir"
                exit 1
            fi

            # 取名按这个顺序走，宁可报错也不许装错东西：
            #   1. 与 bin_name 完全一致（下游产物都该长这样）；
            #   2. 只差大小写 —— 上游产物叫 TrollRestore，索引里写的是 trollrestore，
            #      在大小写不敏感的 macOS 卷上这是同一个名字，用户不该为此买单；
            #   3. 只有一个候选；4. 候选里恰好一个像程序（见 mw_looks_like_program）。
            # 四档都不中，说明产物结构变了，这时候乱挑一个就是把不相干的文件当
            # 程序装上去 —— 报错并列出候选，让人去修产物。
            local bin_lower same_name_case=""
            bin_lower=$(printf '%s' "$bin_name" | tr '[:upper:]' '[:lower:]')
            local chosen=""
            for candidate in "${candidates[@]}"; do
                if [[ "$(basename "$candidate")" == "$bin_name" ]]; then
                    chosen="$candidate"
                    break
                fi
                if [[ -z "$same_name_case" && \
                      "$(basename "$candidate" | tr '[:upper:]' '[:lower:]')" == "$bin_lower" ]]; then
                    same_name_case="$candidate"
                fi
            done
            if [[ -z "$chosen" ]]; then
                chosen="$same_name_case"
            fi

            if [[ -n "$chosen" ]]; then
                echo "$chosen"
                return 0
            fi

            if [[ ${#candidates[@]} -eq 1 ]]; then
                echo -e "${YELLOW}🌊 Warning: No file named '$bin_name' found, using $(basename "${candidates[0]}").${RESET}" >&2
                echo "${candidates[0]}"
                return 0
            fi

            # 候选不止一个（上游把 LICENSE、README 一起发了）：只在**恰好一个**
            # 候选像程序时用它，两个以上就无从判断，报错交给人。
            local -a programs=()
            for candidate in "${candidates[@]}"; do
                if mw_looks_like_program "$candidate"; then
                    programs+=("$candidate")
                fi
            done

            if [[ ${#programs[@]} -eq 1 ]]; then
                echo -e "${YELLOW}🌊 Warning: No file named '$bin_name' found, using $(basename "${programs[0]}").${RESET}" >&2
                echo "${programs[0]}"
                return 0
            fi

            echo -e "${RED_BOLD}🌊 Error: Cannot tell which file is '$bin_name' in this package.${RESET}" >&2
            echo -e "${RED_BOLD}🌊 Candidates:${RESET}" >&2
            for candidate in "${candidates[@]}"; do
                echo -e "${RED_BOLD}🌊   ${candidate#"$extract_dir"/}${RESET}" >&2
            done
            echo -e "${RED_BOLD}🌊 This is a packaging defect; please report it to the administrator.${RESET}" >&2
            rm -rf "$extract_dir"
            exit 1
            ;;
        *)
            # 裸二进制，直接使用下载到的原文件
            echo "$original_file"
            ;;
    esac
}

mw_install_binary() {
    local bin_file="$1"
    local target_dir="$2"
    local bin_name="$3"

    mkdir -p "$target_dir"
    mv "$bin_file" "$target_dir/$bin_name"
    chmod 755 "$target_dir/$bin_name"
}

mw_extract_all() {
    # 解压整包并输出可整体搬运的目录（提示信息走 stderr）
    local original_file="$1"
    local extract_dir="$2"
    local unzip_script="$3"

    case "$original_file" in
        *.zip|*.tar.gz|*.tgz|*.tar.bz2|*.tbz2|*.tar.xz|*.txz|*.tar|*.gz|*.bz2|*.xz|*.conda)
            mkdir -p "$extract_dir"

            # 解压脚本的输出全部转 stderr，保证本函数的 stdout 只有目录路径
            if ! /bin/bash "$unzip_script" "$original_file" "$extract_dir" >&2; then
                echo -e "${RED_BOLD}🌊 Error: Extraction failed.${RESET}" >&2
                rm -rf "$extract_dir"
                exit 1
            fi

            # 只有一个顶层目录时视为包装目录，下沉一层便于后续搬运。
            # 但 lib/bin/include 这些是**内容目录**不是包装目录：像 libcxx 这种
            # 包里只有 lib/ 一个顶层目录，下沉会把 lib/ 摊平掉，依赖的库就再也
            # 不在 <dep>@<版本>/lib 下，路径替换会以为"这个库不存在"。
            local entries=("$extract_dir"/*)
            if [[ ${#entries[@]} -eq 1 && -d "${entries[0]}" ]]; then
                case "$(basename "${entries[0]}")" in
                    lib|bin|sbin|include|share|man|etc|libexec) ;;
                    *)
                        echo "${entries[0]}"
                        return 0
                        ;;
                esac
            fi

            echo "$extract_dir"
            ;;
        *)
            # 裸二进制，没有目录结构
            echo "$original_file"
            ;;
    esac
}

mw_install_tree() {
    # 保留整棵解压目录（依赖包是库包，不能只取一个文件）
    local source_dir="$1"
    local target_dir="$2"
    local bin_name="$3"

    # 重装、以及「上次装到一半就被打断」这两种情形下，目标目录里还留着旧内容。
    # 不清掉的话 `mv source/share target/` 会在已存在的非空目录上失败
    # （Directory not empty），于是这个包从此再也装不上 —— 只能人工删目录。
    mw_assert_inside "$target_dir"
    if [[ -e "$target_dir" ]]; then
        rm -rf "$target_dir"
    fi

    mkdir -p "$target_dir"

    if [[ ! -d "$source_dir" ]]; then
        mv "$source_dir" "$target_dir/$bin_name"
        chmod 755 "$target_dir/$bin_name"
        return 0
    fi

    # 上游的整树产物常常套一层包装目录（nvim 的 nvim-macos-arm64/、ollama 的
    # ollama-dist/）。约定是「产物根就是安装树」，不认包装目录的话
    # bin/<名> 就落在 nvim-macos-arm64/bin/ 下，随即被判成「tree 包却没有 bin/」。
    # 下沉规则与 mw_extract_all 一致：只看目录，且唯一那个不能是 lib/bin/... 这类
    # 内容目录（libcxx 这种只有 lib/ 的包不能下沉）。
    local dirs=()
    local entry
    for entry in "$source_dir"/*; do
        [[ -d "$entry" ]] && dirs+=("$entry")
    done
    if [[ ${#dirs[@]} -eq 1 ]]; then
        case "$(basename "${dirs[0]}")" in
            lib|bin|sbin|include|share|man|etc|libexec) ;;
            *) source_dir="${dirs[0]}" ;;
        esac
    fi

    shopt -s dotglob
    mv "$source_dir"/* "$target_dir"/
    shopt -u dotglob

    # bin/ 下的文件保留可执行权限
    if [[ -d "$target_dir/bin" ]]; then
        find "$target_dir/bin" -type f -exec chmod 755 {} \;
    fi
}

mw_link_tree_binaries() {
    # 把依赖包里 bin/ 下的可执行文件软链到 bin/{名字}@{版本号}，
    # 由已在 PATH 上的 bin/ 目录提供命令，不再依赖“与包同名的二进制”。
    local prefix="$1"
    local relative_dir="$2"
    local version="$3"
    local target_dir="$4"

    local bin_dir="$target_dir/bin"
    if [[ ! -d "$bin_dir" ]]; then
        echo -e "${YELLOW}🌊 Warning: No bin/ directory in this dependency, no command linked.${RESET}"
        return 0
    fi

    local file
    local name
    for file in "$bin_dir"/*; do
        if [[ ! -f "$file" ]]; then
            continue
        fi

        name="$(basename "$file")"
        mw_create_link "$prefix" "$relative_dir/bin" "$name" "$name" "$version" > /dev/null
    done
}

# -------------------- 软链接 --------------------

mw_remove_link_in_other_subdir() {
    # 重装/改分类：清掉另一个目录里指向同一个包同一个版本的旧链接。
    # 只看“名字”会误删别的包的同名命令，所以必须核对目标路径。
    local prefix="$1"
    local link_name="$2"
    local other other_path
    for other in bin sbin; do
        [[ "$other" == "${MW_LINK_SUBDIR:-bin}" ]] && continue
        other_path="$prefix/$other/$link_name"
        [[ -L "$other_path" ]] || continue
        case "$(readlink "$other_path")" in
            *"/$MW_NAME/"*) rm -f "$other_path" ;;
        esac
    done
}

mw_create_versioned_link() {
    # bin/{链接名}@{版本号} -> ../{相对目录}/{目标名}
    # 带版本号的链接永远建（`{命令}@{版本}` 任何已装版本都能直接调用）；
    # `--no-link` 只关掉不带版本号的那条，不影响这里。
    local prefix="$1"
    local relative_dir="$2"
    local target_name="$3"
    local link_name="$4"
    local version="$5"

    local links_dir="$prefix/${MW_LINK_SUBDIR:-bin}"
    local link_path="$links_dir/${link_name}@${version}"
    mw_assert_inside "$link_path"

    mkdir -p "$links_dir"
    if [[ -L "$link_path" || -e "$link_path" ]]; then
        rm -f "$link_path"
    fi

    ln -s "../$relative_dir/$target_name" "$link_path"
}

mw_create_link() {
    # 建两条链接：
    #   bin/{链接名}@{版本号} -> ../{相对目录}/{目标名}（永远建）
    #   bin/{链接名}          -> ../{相对目录}/{目标名}（不带版本号；--no-link 跳过）
    # 软件包：链接名 = 可执行文件名；依赖：每个 bin/ 下的可执行文件各一条
    local prefix="$1"
    local relative_dir="$2"
    local target_name="$3"
    local link_name="$4"
    local version="$5"

    mw_create_versioned_link "$prefix" "$relative_dir" "$target_name" "$link_name" "$version"
    mw_remove_link_in_other_subdir "$prefix" "${link_name}@${version}"

    # `wave install --no-link` 由 pkg/pkginstaller.py 通过这个变量传下来。
    # 以前只 Python 那一步认得旗标，而链接其实是这里建的 —— 于是旗标形同虚设，
    # `install --no-link` 照样会建出 bin/<名>（test/install/format_test.bash 一直在报）。
    # 它只跳过不带版本号的那条；`{命令}@{版本}` 照建。
    if [[ -n "${MW_NO_LINK:-}" ]]; then
        return 0
    fi

    local links_dir="$prefix/${MW_LINK_SUBDIR:-bin}"
    local link_path="$links_dir/$link_name"
    mw_assert_inside "$link_path"

    mkdir -p "$links_dir"
    mw_remove_link_in_other_subdir "$prefix" "$link_name"

    # 重装场景：软链接已存在则先删除再创建
    if [[ -L "$link_path" || -e "$link_path" ]]; then
        rm -f "$link_path"
    fi

    ln -s "../$relative_dir/$target_name" "$link_path"

    echo "$link_path"
}

# -------------------- 产物里的符号链接 --------------------

mw_assert_no_escaping_links() {
    # 解压出来的树里可能带符号链接，其中可能有指向 prefix 之外的 —— 那种链接既能
    # 让随包附带的程序读到隐私文件，也能让后面的 install_name_tool 改写、或者卸载时
    # 的 rm -rf 以用户身份在树外写/删。
    #
    # 为什么必须在这里查、不能指望解压：归档只过滤成员**名字**里的 `../`，与链接
    # **目标**无关。实测 Python 3.15 的 tarfile，filter='tar' 会把
    # `x -> /etc/hosts` 原样解出来；unzip / tar 命令行同样不管目标。
    #
    # 规则与豁免清单的唯一实现是 config/configpaths.py 的 assert_links_inside()，
    # 这里只做转发 —— 换约束时改那一处，别在这里抄第二份。
    #
    # 第二个参数是拒绝时要清掉的临时目录：正常路径上由调用方在装完之后删，而这里
    # 是 exit，轮不到那一步 —— 不删就会把恶意文件原样留在 downloads/tmp 里，
    # 既占地方，也等于把危险的东西留在盘上。
    local tree="$1"
    local cleanup="${2:-}"
    if [[ ! -d "$tree" ]]; then
        # 裸二进制（无扩展名）不解压，产物就是一个普通文件，不可能含符号链接 ——
        # 所以这里没有可查的东西。但仍然要**说一句**：安装过程里最糟的是「悄悄
        # 跳过了什么」，用户看不见这一行会以为根本没查（MacWave 4.2.0 装 yq 就是这样）。
        echo "🌊 Running security checks..."
        echo "🌊 Single-file payload: nothing was unpacked, so there are no links to check."
        return 0
    fi

    # 安装过程里让用户看到这一步在干什么：检查是静默的，只有出问题才说话，
    # 所以不说一句的话，安装会在「解压成功」之后突兀地停住或报错。
    echo "🌊 Running security checks..."

    local checker="$MW_PREFIX/config/configpaths.py"
    if [[ ! -f "$checker" ]]; then
        echo -e "${RED_BOLD}🌊 Error: config/configpaths.py not found; cannot verify links in the payload.${RESET}"
        echo "🌊 Reinstall MacWave with lib/install.sh."
        exit 1
    fi

    if ! python3 "$checker" --check-links "$tree" "${MW_NAME}@${MW_VERSION}"; then
        # assert_links_inside 已经把所有细节打在 stderr，这里只补一句「没装」，
        # 免得用户以为半成品已经落地。
        if [[ -n "$cleanup" && -d "$cleanup" ]]; then
            rm -rf "$cleanup"
        fi
        echo -e "${RED_BOLD}🌊 Error: ${MW_NAME}@${MW_VERSION} was not installed.${RESET}"
        exit 1
    fi
}

# -------------------- _DEPS --------------------

mw_write_deps_file() {
    # 每行一个依赖，形如 "a@1.0"
    local target_dir="$1"
    local deps_str="$2"
    local deps_file="$target_dir/_DEPS"

    : > "$deps_file"

    if [[ -z "$deps_str" ]]; then
        return 0
    fi

    local line
    while IFS= read -r line; do
        if [[ -n "$line" ]]; then
            echo "\"$line\"" >> "$deps_file"
        fi
    done <<< "$deps_str"
}

# -------------------- 标记文件 --------------------

mw_tag_add_depender() {
    # 在依赖目录下记录“谁依赖了我”
    local dir="$1"
    local name="$2"
    local version="$3"

    mw_tagger create "$dir" "$name" "$version"
}

mw_tag_remove_depender() {
    local dir="$1"
    local kind="$2"
    local name="$3"
    local version="$4"

    mw_tagger delete "$dir" "$name" "$version"
}

mw_tag_has_marks() {
    local dir="$1"

    mw_tagger has-marks "$dir"
}

# -------------------- 路径安全兜底 --------------------

mw_assert_inside() {
    # 目标路径必须落在 PREFIX 之内。Python 侧已经校验过输入字符，
    # 这里再兜一层，避免将来有别的调用方绕过校验。
    local path="$1"
    case "$path" in
        "$MW_PREFIX"/*) return 0 ;;
        *)
            echo -e "${RED_BOLD}🌊 Error: Refusing to write outside ${MW_PREFIX}: ${path}${RESET}" >&2
            exit 1
            ;;
    esac
}

# -------------------- 通用安装流程 --------------------

mw_install_package_tree() {
    # 整树软件包：整棵目录原样落到 bin/{名称}@{版本}/ 下，并在安装目录留下
    # .is_a_tree 标记（给安装后的逻辑看：链接目标、binary_path 显示）。
    # 索引里对应 install: "tree"。
    #
    # bin/ 下的**每个可执行文件**都链出去，不只 bin_name：像 dtc 的 fdtget/fdtput、
    # testdisk 的 photorec、dpkg 的 dpkg-deb 都是同一个包里必须一起用的命令，
    # 只链一个等于把包装残。主命令（bin_name）必须是其中之一，否则安装失败。
    local tree_dir="$1"

    mw_install_tree "$tree_dir" "$MW_TARGET_DIR" "$MW_BIN_NAME"

    local bin_file="$MW_TARGET_DIR/bin/$MW_BIN_NAME"
    if [[ ! -f "$bin_file" ]]; then
        echo -e "${RED_BOLD}🌊 Error: This is a tree package but it has no bin/${MW_BIN_NAME}.${RESET}" >&2
        echo -e "${YELLOW}🌊 An install form declared as tree must ship bin/${MW_BIN_NAME}.${RESET}" >&2
        exit 1
    fi

    : > "$MW_TARGET_DIR/.is_a_tree"

    MW_LINK_PATH="$(mw_create_link "$MW_PREFIX" "$MW_RELATIVE_DIR/bin" "$MW_BIN_NAME" "$MW_BIN_NAME" "$MW_VERSION")"

    local entry name
    for entry in "$MW_TARGET_DIR/bin"/*; do
        [[ -f "$entry" && -x "$entry" ]] || continue
        name="$(basename "$entry")"
        [[ "$name" == "$MW_BIN_NAME" ]] && continue
        mw_create_link "$MW_PREFIX" "$MW_RELATIVE_DIR/bin" "$name" "$name" "$MW_VERSION" >/dev/null
    done
}

mw_install_artifact() {
    # 软件包与依赖共用的安装流程，区别只在安装形态：
    #   binary：只取一个可执行文件（软件包）
    #   tree  ：保留整棵解压目录
    #            - 软件包与依赖同构：整树落在 Shore/{名}/{版本}/，
    #              它的 bin/ 下每个可执行文件各链一条到 <根>/bin/
    local info_str="$1"
    local deps_str="$2"
    local install_mode="${3:-}"
    local artifact_kind="${4:-dependency}"

    mw_parse_info "$info_str"
    # 调用方没指定形态时，以索引记录里的 install 字段为准（缺省 binary）
    if [[ -z "$install_mode" ]]; then
        install_mode="$MW_INSTALL_MODE"
    fi
    mw_assert_inside "$MW_TARGET_DIR"

    # 包声明 sudo 时，主命令与整树里的其它命令都链进 sbin/；依赖永远进 bin/。
    MW_LINK_SUBDIR="bin"
    if [[ "$artifact_kind" == "package" && "$MW_SUDO" == "1" ]]; then
        MW_LINK_SUBDIR="sbin"
    fi

    local unzip_script="$MW_PREFIX/pkg/unarchive.sh"
    if [[ ! -f "$unzip_script" ]]; then
        echo -e "${RED_BOLD}🌊 Error: unarchive.sh not found.${RESET}"
        exit 1
    fi

    local download_tmp="$MW_PREFIX/downloads/tmp"
    local original_file
    original_file="$(mw_locate_original_file "$download_tmp" "$MW_ORIGINAL_NAME")"

    mw_verify_sha256 "$original_file" "$MW_SHA256"

    echo "🌊 Extracting package..."
    local extract_dir="$download_tmp/extract_$$"
    MW_RELATIVE_DIR="${MW_TARGET_DIR#"$MW_PREFIX"/}"

    if [[ "$install_mode" == "tree" ]]; then
        local tree_dir
        tree_dir="$(mw_extract_all "$original_file" "$extract_dir" "$unzip_script")"
        mw_assert_no_escaping_links "$tree_dir" "$extract_dir"
        if [[ "$artifact_kind" == "package" ]]; then
            mw_install_package_tree "$tree_dir"
        else
            mw_install_tree "$tree_dir" "$MW_TARGET_DIR" "$MW_BIN_NAME"
            mw_link_tree_binaries "$MW_PREFIX" "$MW_RELATIVE_DIR" "$MW_VERSION" "$MW_TARGET_DIR"
        fi
    else
        local bin_file
        bin_file="$(mw_extract_binary "$original_file" "$extract_dir" "$unzip_script" "$MW_BIN_NAME")"
        mw_assert_no_escaping_links "$extract_dir" "$extract_dir"
        mw_install_binary "$bin_file" "$MW_TARGET_DIR" "$MW_BIN_NAME"
        MW_LINK_PATH="$(mw_create_link "$MW_PREFIX" "$MW_RELATIVE_DIR" "$MW_BIN_NAME" "$MW_BIN_NAME" "$MW_VERSION")"
    fi

    rm -rf "$extract_dir"
    rm -f "$original_file"

    # 安装形态可能从 sudo 改成非 sudo（或反过来）：标记始终按本次声明重写。
    rm -f "$MW_TARGET_DIR/$MW_SUDO_MARKER"
    if [[ "$MW_SUDO" == "1" ]]; then
        : > "$MW_TARGET_DIR/$MW_SUDO_MARKER"

        # 真正的“必须 sudo”：目标归 root，普通用户没有执行位。
        # sbin 目录保持 0755，保证 PATH 查找/command -v 正常；限制落在目标上。
        local protected
        if [[ "$MW_INSTALL_MODE" == "tree" ]]; then
            protected="$MW_TARGET_DIR/bin"
        else
            protected="$MW_TARGET_DIR/$MW_BIN_NAME"
        fi
        chown -R 0:0 "$MW_TARGET_DIR" || {
            echo -e "${RED_BOLD}🌊 Error: cannot chown the sudo package to root:wheel.${RESET}" >&2
            exit 1
        }
        chmod 700 "$protected" || {
            echo -e "${RED_BOLD}🌊 Error: cannot make $protected root-only.${RESET}" >&2
            exit 1
        }
        if [[ -d "$MW_PREFIX/sbin" ]]; then
            chown 0:0 "$MW_PREFIX/sbin" || true
            chmod 755 "$MW_PREFIX/sbin" || true
        fi
    fi

    mw_write_deps_file "$MW_TARGET_DIR" "$deps_str"
}
