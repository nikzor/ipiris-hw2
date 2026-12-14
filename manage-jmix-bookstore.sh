#!/usr/bin/env bash
set -euo pipefail
trap 'echo "Ошибка на строке $LINENO. Выполнение остановлено." >&2' ERR

prefix=ipiris21
network=$prefix-network
subnet=$prefix-subnet
vm=$prefix-docker-engine
disk=$vm-boot-disk
key=$HOME/.ssh/$vm
zone=ru-central1-d
report=()

fail() { echo "Ошибка: $*" >&2; exit 1; }

if [[ $# != 1 || ( ${1:-} != create && ${1:-} != delete ) ]]; then
    echo "Использование: $0 create|delete" >&2
    exit 2
fi
mode=$1
if [[ $mode == create ]]; then
    missing=0
    for file in "$key" "$key.pub"; do
        if [[ ! -f $file ]]; then
            echo "Отсутствует файл: $file" >&2
            missing=1
        fi
    done
    if (( missing )); then exit 1; fi
fi

# Ошибка CLI должна остановить сценарий, а не означать отсутствие ресурса.
lookup() {
    local data
    data=$(yc "$1" "$2" list --format json) || return 1
    python3 -c '
import json, sys
items = json.load(sys.stdin)
if not isinstance(items, list):
    sys.exit("Ожидался список ресурсов")
matches = [x for x in items if x.get("name") == sys.argv[1]]
if len(matches) > 1:
    sys.exit("Неоднозначное имя ресурса")
print("yes" if matches else "no")
' "$3" <<< "$data"
}

create_resource() {
    local service=$1 kind=$2 name=$3 found
    shift 3
    found=$(lookup "$service" "$kind" "$name")
    if [[ $found == yes ]]; then
        report+=("$name — уже существует")
        return 0
    fi
    echo "Создание $name..."
    yc "$service" "$kind" create --name "$name" "$@" >/dev/null
    report+=("$name — создано")
}

create_vm() {
    local found has_disk
    found=$(lookup compute instance "$vm")
    has_disk=$(lookup compute disk "$disk")
    if [[ $found == yes ]]; then
        report+=("$vm — уже существует")
        if [[ $has_disk == yes ]]; then
            report+=("$disk — уже существует")
        else
            report+=("$disk — диск с ожидаемым именем не найден")
        fi
        return 0
    fi
    if [[ $has_disk == yes ]]; then
        fail "ВМ отсутствует, но диск $disk существует. Проверь его содержимое и принадлежность перед повторным запуском."
    fi
    compose=$(mktemp)
    trap 'rm -f "$compose"' EXIT
    cat > "$compose" <<'YAML'
version: "3.7"
services:
  postgres:
    image: postgres:15
    restart: always
    environment:
      POSTGRES_USER: root
      POSTGRES_PASSWORD: root
      POSTGRES_DB: bookstore
  bookstore:
    image: jmix/jmix-bookstore
    restart: always
    depends_on:
      - postgres
    environment:
      MAIN_DATASOURCE_URL: jdbc:postgresql://postgres/bookstore
    ports:
      - "8080:8080"
YAML
    echo "Создание $vm и $disk..."
    yc compute instance create-with-container \
        --name "$vm" --hostname "$vm" --zone "$zone" \
        --platform standard-v3 --cores 2 --core-fraction 20 --memory 8GB \
        --preemptible --create-boot-disk "name=$disk,type=network-ssd,size=25GB" \
        --network-interface "subnet-name=$subnet,nat-ip-version=ipv4" \
        --ssh-key "$key.pub" --docker-compose-file "$compose" >/dev/null
    report+=("$vm — создано" "$disk — создано вместе с ВМ")
}

delete_resource() {
    local found
    found=$(lookup "$1" "$2" "$3")
    if [[ $found == no ]]; then
        report+=("$3 — отсутствует, пропущено")
        return 0
    fi
    echo "Удаление $3..."
    yc "$1" "$2" delete --name "$3" </dev/null >/dev/null
    report+=("$3 — удалено")
}

if [[ $mode == create ]]; then
    create_resource vpc network "$network"
    create_resource vpc subnet "$subnet" --network-name "$network" \
        --zone "$zone" --range 192.168.10.0/24
    create_vm
    ip=$(yc compute instance get --name "$vm" --format json | python3 -c '
import json, sys, ipaddress
nic = json.load(sys.stdin)["network_interfaces"][0]
print(ipaddress.IPv4Address(nic["primary_v4_address"]["one_to_one_nat"]["address"]))
')
    echo "ssh -i ~/.ssh/$vm yc-user@$ip"
    echo "http://$ip:8080"
    echo "Первый запуск приложения может занять несколько минут."
else
    delete_resource compute instance "$vm"
    delete_resource compute disk "$disk"
    delete_resource vpc subnet "$subnet"
    delete_resource vpc network "$network"
fi
printf '%s\n' "${report[@]}"
