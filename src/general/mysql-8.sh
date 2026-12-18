#!/usr/bin/env bash

set -euo pipefail

readonly CONTAINER_NAME="${MYSQL_8_CONTAINER_NAME:-mysql-8}"
readonly VOLUME_NAME="${MYSQL_8_VOLUME_NAME:-mysql-8-data}"
readonly IMAGE_NAME="${MYSQL_8_IMAGE:-mysql:8.0}"
readonly READY_TIMEOUT_SECONDS=60
readonly CONFIG_DIR="${MYSQL_8_CONFIG_DIR:-${XDG_STATE_HOME:-${HOME}/.local/state}/dev-assistant/mysql-8}"
readonly DEFAULT_PORT="${MYSQL_8_DEFAULT_PORT:-33080}"
readonly DEFAULT_ROOT_PASSWORD="${MYSQL_8_DEFAULT_ROOT_PASSWORD:-root-secret}"

usage() {
  cat <<EOF
Usage:
  $(basename "$0") start [--port=PORT] [--root-password=PASSWORD]
  $(basename "$0") stop
  $(basename "$0") show
  $(basename "$0") down
  $(basename "$0") root
  $(basename "$0") db:create --name=DATABASE [--user=USER] [--password=PASSWORD]
  $(basename "$0") db:import --name=DATABASE --file=FILE
  $(basename "$0") db:connect DATABASE

Defaults:
  Port: $DEFAULT_PORT
  Root password: $DEFAULT_ROOT_PASSWORD
  For acme_db: user acme_user, password acme_secret
EOF
}

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

require_docker() {
  command -v docker >/dev/null 2>&1 || fail "Docker is not installed or is not in PATH."
  docker info >/dev/null 2>&1 || fail "The Docker daemon is not available."
}

container_exists() {
  docker inspect "$CONTAINER_NAME" >/dev/null 2>&1
}

container_is_running() {
  [[ "$(docker inspect --format '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" == "true" ]]
}

require_running_container() {
  require_docker
  container_is_running || fail "The '$CONTAINER_NAME' container is not running. Run '$0 start' first."
}

validate_port() {
  local port="$1"

  [[ "$port" =~ ^[0-9]+$ ]] || fail "Port must be an integer between 1 and 65535."
  ((port >= 1 && port <= 65535)) || fail "Port must be an integer between 1 and 65535."
}

validate_identifier() {
  local label="$1"
  local value="$2"

  [[ "$value" =~ ^[A-Za-z0-9_]+$ ]] ||
    fail "$label may contain only letters, numbers, and underscores."
}

require_value() {
  local option="$1"
  local value="$2"

  [[ -n "$value" ]] || fail "$option requires a non-empty value."
}

parse_options() {
  local option

  declare -gA PARSED_OPTIONS=()
  shift

  for option in "$@"; do
    [[ "$option" == --*=* ]] || fail "Invalid option '$option'. Options must use --name=value."

    local key="${option%%=*}"
    local value="${option#*=}"

    case "$key" in
      --port|--root-password|--name|--user|--password|--file)
        [[ ! -v "PARSED_OPTIONS[$key]" ]] || fail "Option '$key' was provided more than once."
        PARSED_OPTIONS["$key"]="$value"
        ;;
      *)
        fail "Unknown option '$key'."
        ;;
    esac
  done
}

reject_unexpected_options() {
  local allowed
  local key

  for key in "${!PARSED_OPTIONS[@]}"; do
    allowed=false
    for expected in "$@"; do
      if [[ "$key" == "$expected" ]]; then
        allowed=true
        break
      fi
    done
    "$allowed" || fail "Option '$key' is not valid for '$COMMAND'."
  done
}

run_mysql() {
  docker exec -i "$CONTAINER_NAME" sh -c \
    'export MYSQL_PWD="$MYSQL_ROOT_PASSWORD"; exec mysql --protocol=socket --user=root "$@"' \
    sh "$@"
}

wait_for_mysql() {
  local attempt=0

  printf 'Waiting for MySQL 8 to become ready'
  until docker exec "$CONTAINER_NAME" sh -c \
    'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysqladmin --protocol=socket --user=root ping --silent' \
    >/dev/null 2>&1; do
    container_is_running || fail "\nThe '$CONTAINER_NAME' container stopped during startup. Check its logs with 'docker logs $CONTAINER_NAME'."
    ((attempt >= READY_TIMEOUT_SECONDS)) &&
      fail "\nMySQL did not become ready within ${READY_TIMEOUT_SECONDS} seconds. Check 'docker logs $CONTAINER_NAME'."
    printf '.'
    sleep 1
    attempt=$((attempt + 1))
  done
  printf '\n'
}

start_mysql() {
  local port="${PARSED_OPTIONS[--port]-$DEFAULT_PORT}"
  local root_password="${PARSED_OPTIONS[--root-password]-$DEFAULT_ROOT_PASSWORD}"
  local configured_port
  local configured_root_password
  local environment_entry

  require_value "--port" "$port"
  require_value "--root-password" "$root_password"
  validate_port "$port"
  require_docker

  if container_is_running; then
    fail "The '$CONTAINER_NAME' container is already running. Stop it before starting it again."
  fi

  if container_exists; then
    configured_root_password=""
    while IFS= read -r environment_entry; do
      if [[ "$environment_entry" == MYSQL_ROOT_PASSWORD=* ]]; then
        configured_root_password="${environment_entry#MYSQL_ROOT_PASSWORD=}"
        break
      fi
    done < <(
      docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$CONTAINER_NAME"
    )
    configured_port="$(
      docker inspect \
        --format '{{(index (index .HostConfig.PortBindings "3306/tcp") 0).HostPort}}' \
        "$CONTAINER_NAME"
    )"

    [[ "$configured_root_password" == "$root_password" ]] ||
      fail "The existing '$CONTAINER_NAME' container uses a different root password."
    [[ "$configured_port" == "$port" ]] ||
      fail "The existing '$CONTAINER_NAME' container uses port $configured_port instead of $port."

    docker start "$CONTAINER_NAME" >/dev/null
    wait_for_mysql
    printf "MySQL 8 is running on port %s.\n" "$port"
    return
  fi

  docker run --detach \
    --name "$CONTAINER_NAME" \
    --publish "${port}:3306" \
    --env "MYSQL_ROOT_PASSWORD=${root_password}" \
    --volume "${VOLUME_NAME}:/var/lib/mysql" \
    "$IMAGE_NAME" >/dev/null

  wait_for_mysql
  printf "MySQL 8 is running on port %s.\n" "$port"
}

stop_mysql() {
  require_docker

  if ! container_exists; then
    printf "The '%s' container is already stopped (it does not exist).\n" "$CONTAINER_NAME"
    return
  fi

  if ! container_is_running; then
    printf "The '%s' container is already stopped.\n" "$CONTAINER_NAME"
    return
  fi

  docker stop "$CONTAINER_NAME" >/dev/null
  printf "MySQL 8 container stopped.\n"
}

show_mysql() {
  local environment_entry
  local image
  local port
  local root_password=""
  local status

  require_docker

  if ! container_exists; then
    image="-"
    status="not created"
    port="-"
    root_password="-"
  else
    image="$(docker inspect --format '{{.Config.Image}}' "$CONTAINER_NAME")"
    status="$(docker inspect --format '{{.State.Status}}' "$CONTAINER_NAME")"
    port="$(
      docker inspect \
        --format '{{(index (index .HostConfig.PortBindings "3306/tcp") 0).HostPort}}:3306' \
        "$CONTAINER_NAME"
    )"
    while IFS= read -r environment_entry; do
      if [[ "$environment_entry" == MYSQL_ROOT_PASSWORD=* ]]; then
        root_password="${environment_entry#MYSQL_ROOT_PASSWORD=}"
        break
      fi
    done < <(
      docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$CONTAINER_NAME"
    )
    [[ -n "$root_password" ]] || root_password="-"
  fi

  printf '    container: %s\n' "$CONTAINER_NAME"
  printf '    image: %s\n' "$image"
  printf '    status: %s\n' "$status"
  printf '    port: %s\n' "$port"
  printf '    root password: %s\n' "$root_password"
}

down_mysql() {
  require_docker

  if container_exists; then
    docker rm --force "$CONTAINER_NAME" >/dev/null
    printf "MySQL 8 container removed. Its volume was kept.\n"
  else
    printf "The '%s' container is already removed.\n" "$CONTAINER_NAME"
  fi
}

connect_root() {
  require_running_container
  docker exec --interactive --tty \
    "$CONTAINER_NAME" \
    sh -c 'export MYSQL_PWD="$MYSQL_ROOT_PASSWORD"; exec mysql --protocol=socket --user=root'
}

sql_quote() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\'/\'\'}"
  printf "'%s'" "$value"
}

save_database_credentials() {
  local name="$1"
  local user="$2"
  local password="$3"
  local temporary_file

  mkdir -p "$CONFIG_DIR"
  chmod 700 "$CONFIG_DIR"
  temporary_file="$(mktemp "${CONFIG_DIR}/.credentials.XXXXXX")"
  printf '%s\0%s\0' "$user" "$password" >"$temporary_file"
  chmod 600 "$temporary_file"
  mv "$temporary_file" "${CONFIG_DIR}/${name}.credentials"
}

create_database() {
  local name="${PARSED_OPTIONS[--name]-}"
  local credential_prefix
  local user
  local password
  local quoted_password

  require_value "--name" "$name"
  validate_identifier "Database name" "$name"
  credential_prefix="${name%_db}"
  user="${PARSED_OPTIONS[--user]-${credential_prefix}_user}"
  password="${PARSED_OPTIONS[--password]-${credential_prefix}_secret}"
  require_value "--user" "$user"
  require_value "--password" "$password"
  validate_identifier "User name" "$user"
  require_running_container

  quoted_password="$(sql_quote "$password")"
  run_mysql <<EOF
CREATE DATABASE IF NOT EXISTS \`$name\`;
CREATE USER IF NOT EXISTS '$user'@'%' IDENTIFIED BY $quoted_password;
ALTER USER '$user'@'%' IDENTIFIED BY $quoted_password;
GRANT ALL PRIVILEGES ON \`$name\`.* TO '$user'@'%';
FLUSH PRIVILEGES;
EOF

  save_database_credentials "$name" "$user" "$password"
  printf "Created database '%s' and user '%s'.\n" "$name" "$user"
}

import_database() {
  local name="${PARSED_OPTIONS[--name]-}"
  local file="${PARSED_OPTIONS[--file]-}"

  require_value "--name" "$name"
  require_value "--file" "$file"
  validate_identifier "Database name" "$name"
  [[ -f "$file" ]] || fail "Import file '$file' does not exist or is not a regular file."
  require_running_container

  run_mysql --database="$name" <"$file"
  printf "Imported '%s' into database '%s'.\n" "$file" "$name"
}

connect_database() {
  local name="$1"
  local credentials_file
  local credentials=()
  local user
  local password

  validate_identifier "Database name" "$name"
  credentials_file="${CONFIG_DIR}/${name}.credentials"
  [[ -f "$credentials_file" ]] ||
    fail "No stored credentials for database '$name'. Run 'db:create' first."
  [[ "$(stat -c '%a' "$credentials_file")" == "600" ]] ||
    fail "Credential file '$credentials_file' must have owner-only permissions (600)."

  mapfile -d '' -t credentials <"$credentials_file"
  [[ "${#credentials[@]}" -eq 2 && -n "${credentials[0]}" && -n "${credentials[1]}" ]] ||
    fail "Stored credentials for database '$name' are invalid."
  user="${credentials[0]}"
  password="${credentials[1]}"

  require_running_container
  docker exec --interactive --tty \
    --env "MYSQL_PWD=$password" \
    "$CONTAINER_NAME" \
    mysql --protocol=socket --user="$user" --database="$name"
}

main() {
  COMMAND="${1:-}"

  case "$COMMAND" in
    start)
      parse_options "$@"
      reject_unexpected_options --port --root-password
      start_mysql
      ;;
    stop)
      parse_options "$@"
      reject_unexpected_options
      stop_mysql
      ;;
    show)
      [[ "$#" -eq 1 ]] || fail "Usage: $(basename "$0") show"
      show_mysql
      ;;
    down)
      [[ "$#" -eq 1 ]] || fail "Usage: $(basename "$0") down"
      down_mysql
      ;;
    root)
      [[ "$#" -eq 1 ]] || fail "Usage: $(basename "$0") root"
      connect_root
      ;;
    db:create)
      parse_options "$@"
      reject_unexpected_options --name --user --password
      create_database
      ;;
    db:import)
      parse_options "$@"
      reject_unexpected_options --name --file
      import_database
      ;;
    db:connect)
      [[ "$#" -eq 2 ]] || fail "Usage: $(basename "$0") db:connect DATABASE"
      connect_database "$2"
      ;;
    -h|--help|help|"")
      usage
      ;;
    *)
      usage >&2
      fail "Unknown command '$COMMAND'."
      ;;
  esac
}

main "$@"
