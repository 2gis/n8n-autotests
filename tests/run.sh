#!/usr/bin/env bash

set -euo pipefail

# Цвета для вывода
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Глобальные переменные
N8N_API_TOKEN=$(cat .vault/kv/"${N8N_API_KEY_SECRET}")
N8N_API_URL="${N8N_API_URL:-"https://n8n.istio.k8s.2gis.dev"}"
TEST_USER_EMAIL="tests@example.com"
TEST_USER_PASSWORD="$(head -c16 /dev/urandom | base64)"
TEST_USER_FIRST_NAME="Test"
TEST_USER_LAST_NAME="User"
TEST_WORKFLOW_NAME="Test Workflow API Trigger"
TEST_WORKFLOW_ID=""
TEST_WORKFLOW_TAG_NAME="autoUpdateTests"
TEST_WORKFLOW_TAG_ID=""
TEST_USER_ID=""

# Функции для логирования
log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# Проверка переменных окружения
check_environment() {
    log_info "Проверка переменных окружения..."

    if [[ -z "${N8N_API_TOKEN:-}" ]]; then
        log_error "Переменная N8N_API_TOKEN не установлена"
        exit 1
    fi

    if [[ -z "${N8N_API_URL:-}" ]]; then
        log_error "Переменная N8N_API_URL не установлена"
        exit 1
    fi

    log_success "Переменные окружения настроены корректно"
}

check_test_user_wf_tag(){
    log_info "Проверка существования тестового пользователя, workflow и Tag..."

    local response
    # Ищем пользователя по Email
    if response="$(api_request "GET" "/users/${TEST_USER_EMAIL}" "" "200")" ; then
        TEST_USER_ID=$(echo "$response" | jq -r '.id')
        cleanup_user
    else
      log_success "Тестовый пользователь не найден, будет создан новый"
    fi

    # Ищем Workflow
    if response=$(api_request "GET" "/workflows?tags=$TEST_WORKFLOW_TAG_NAME" "" "200"); then
      # Извлекаем все ID workflow из JSON ответа
      local workflow_ids=$(echo "$response" | jq -r '.data[].id')
      if [[ -n "$workflow_ids" ]]; then
        log_info "Удаляем найденные workflow..."
        while IFS= read -r workflow_id; do
          if [[ -n "$workflow_id" ]]; then
            log_info "Удаляем workflow с ID: $workflow_id"
            TEST_WORKFLOW_ID="$workflow_id"
            cleanup_workflow
          fi
        done <<< "$workflow_ids"
        log_success "Все найденные workflow удалены"
      fi
    log_success "Тестовый workflow не найден, будет создан новый"
    else
      log_error "Некорректный ответ от API при поиске workflow, $response"
    fi

    # Ищем Tag по имени
    if response="$(api_request "GET" "/tags" "" "200")" ; then
        TEST_WORKFLOW_TAG_ID=$(echo "$response" | jq -r --arg tag "${TEST_WORKFLOW_TAG_NAME}" '.data[] | select(.name == $tag) | .id')
        if [[ -n "$TEST_WORKFLOW_TAG_ID" ]]; then
            log_info "Тестовый Tag найден"
            cleanup_tag
        else
            log_success "Тестовый Tag не найден, будет создан новый"
        fi
    else
      log_error "Некорректный ответ от API при поиске Tag, $response"
    fi

    # Очищаем переменные после проверки и очистки
    TEST_WORKFLOW_ID=""
    TEST_WORKFLOW_TAG_ID=""
    TEST_USER_ID=""
}

# Функция для выполнения API запросов
api_request() {
    local method="$1"

    case "$2" in
        "/healthz"|"/webhook/update-test")
            local endpoint="$2"
            ;;
        *)
            local endpoint="/api/v1$2"
            ;;
    esac

    local data="${3:-}"
    local expected_status="${4:-200}"

    local url="${N8N_API_URL}${endpoint}"
    local response_file=$(mktemp)
    local status_code

    if [[ -n "$data" ]]; then
        status_code=$(curl -s -w "%{http_code}" -X "$method" \
            -H "Content-Type: application/json" \
            -H "X-N8N-API-KEY: $N8N_API_TOKEN" \
            -d "$data" \
            "$url" -o "$response_file")

    else
        status_code=$(curl -s -w "%{http_code}" -X "$method" \
            -H "X-N8N-API-KEY: $N8N_API_TOKEN" \
            "$url" -o "$response_file")
    fi
    if [[ "$status_code" != "$expected_status" ]]; then
        log_error "API запрос неуспешен. Ожидался статус $expected_status, получен $status_code"
        log_error "Ответ: $(cat "$response_file")"
        rm -f "$response_file"
        return 1
    fi

    cat "$response_file"
    rm -f "$response_file"
    return 0
}

# Тест 0: Проверка health check
test_health_check() {
    log_info "Тест 0: Проверка health check..."

    if api_request "GET" "/healthz" "" "200" > /dev/null; then
        log_success "Health check - ok"
        return 0
    else
        log_error "Health check - error"
        return 1
    fi
}

# Тест 1: Создание пользователя
test_create_user() {
    log_info "Тест 1: Создание тестового пользователя..."

    local user_data=$(cat <<EOF
[
  {
      "email": "$TEST_USER_EMAIL",
      "password": "$TEST_USER_PASSWORD",
      "firstName": "$TEST_USER_FIRST_NAME",
      "lastName": "$TEST_USER_LAST_NAME"
  }
]
EOF
)

    if response="$(api_request "POST" "/users" "$user_data" "201")"; then
        TEST_USER_ID=$(echo "$response" | jq -r '.[0].user.id // empty' )
        if [[ -n "$TEST_USER_ID" ]]; then
            log_success "Пользователь создан с ID: $TEST_USER_ID"
            return 0
        else
            log_error "Не удалось получить ID созданного пользователя"
            return 1
        fi
    else
        log_error "Не удалось создать пользователя response: $response"
        return 1
    fi
}

# Тест 2: Создание Tag для добавления к workflow
test_create_workflow_tag() {
    log_info "Тест 2: Создание Tag для workflow..."

    local tag_data=$(cat <<EOF
{
    "name": "$TEST_WORKFLOW_TAG_NAME"
}
EOF
)
    local response
    if response=$(api_request "POST" "/tags" "$tag_data" "201"); then
        TEST_WORKFLOW_TAG_ID=$(echo "$response" | jq -r '.id // empty')
        if [[ -n "$TEST_WORKFLOW_TAG_ID" ]]; then
            log_success "Tag создан с ID: $TEST_WORKFLOW_TAG_ID"
            return 0
        else
            log_error "Не удалось получить ID созданного Tag"
            return 1
        fi
    else
        log_error "Не удалось создать Tag: $response"
        return 1
    fi
}
# Тест 3: Создание workflow
test_create_workflow() {
    log_info "Тест 3: Создание тестового workflow..."

    local workflow_data=$(cat <<EOF
{
    "name": "$TEST_WORKFLOW_NAME",
    "nodes": [
        {
            "parameters": {
                "path": "tests-webhook",
                "options": {}
            },
            "name": "Webhook",
            "type": "n8n-nodes-base.webhook",
            "typeVersion": 2,
            "position": [0, 0]
        }
    ],
    "connections": {},
    "settings": {
      "executionOrder": "v1"
    }
}
EOF
)
    local tag_data=$(cat <<EOF
[{
    "id": "$TEST_WORKFLOW_TAG_ID"
}]
EOF
)

    local response
    # Создание Workflow
    if response=$(api_request "POST" "/workflows" "$workflow_data" "200"); then
        TEST_WORKFLOW_ID=$(echo "$response" | jq -r '.id // empty')
        if [[ -n "$TEST_WORKFLOW_ID" ]]; then
            log_success "Workflow создан с ID: $TEST_WORKFLOW_ID"
            # Добавляем Tag к Workflow, чтоб было проще искать потом
            if response=$(api_request "PUT" "/workflows/$TEST_WORKFLOW_ID/tags" "$tag_data" "200"); then
              log_success "Tag добавлен к Workflow $TEST_WORKFLOW_ID "
            else
                log_error "Не удалось добавить Tag: $response"
                return 1
            fi
            return 0
        else
            log_error "Не удалось получить ID созданного workflow"
            return 1
        fi
    else
        log_error "Не удалось создать workflow"
        return 1
    fi
}

# Тест 3: Активация workflow
test_activate_workflow() {
    log_info "Тест 3: Активация workflow..."

    if [[ -z "$TEST_WORKFLOW_ID" ]]; then
        log_error "ID workflow не найден"
        return 1
    fi

    local response
    if response=$(api_request "POST" "/workflows/$TEST_WORKFLOW_ID/activate" "" "200"); then
        local active_status=$(echo "$response" | jq -r '.active // empty')
        if [[ "$active_status" == "true" ]]; then
            log_success "Workflow активирован успешно"
            return 0
        else
            log_error "Не удалось активировать workflow"
            return 1
        fi
    else
        log_error "Не удалось выполнить активацию workflow"
        return 1
    fi
}

# Тест 4: Проверка работоспособности workflow
# Предварительно созданный на  Stage.
# До решения https://github.com/n8n-io/n8n/pull/15486 нет возможности создавать активировать хуки череp API
test_workflow_execution() {
    log_info "Тест 4: Проверка работоспособности workflow..."

    local response
    if response=$(api_request "GET" "/webhook/update-test" "" "200"); then
        log_success "Workflow выполнен успешно"
    else
        log_error "Не удалось запустить workflow"
        echo $response
        return 1
    fi
}

# Тест 5: Запрос количества созданных workflow
test_workflow_count() {
    log_info "Тест 5: Получение количества workflow..."

    local response
    if response=$(api_request "GET" "/workflows" "" "200"); then
        local count=$(echo "$response" | jq -r '.data | length')
        if [[ $count -gt 0 ]]; then
            log_success "Количество workflow: $count"
            return 0
        else
            log_error "Нет созданных workflow"
            return 1
        fi
    else
        log_error "Не удалось получить список workflow"
        return 1
    fi
}

# Тест 6: Получение списка executions
test_executions_list() {
    log_info "Тест 6: Получение списка executions..."

    local response
    if response=$(api_request "GET" "/executions" "" "200"); then
        local count=$(echo "$response" | jq -r '.data | length')
        if [[ $count -gt 0 ]]; then
            log_success "Количество executions: $count"
            return 0
        else
            log_error "Нет executions"
            return 1
        fi
    else
        log_error "Не удалось получить список executions"
        return 1
    fi
}

# Очистка: Удаление тестового workflow
cleanup_workflow() {
    log_info "Очистка: Удаление тестового workflow..."

    if [[ -n "$TEST_WORKFLOW_ID" ]]; then
        if api_request "DELETE" "/workflows/$TEST_WORKFLOW_ID" "" "200" > /dev/null; then
            log_success "Тестовый workflow удален"
        else
            log_warning "Не удалось удалить тестовый workflow"
        fi
    else
        log_warning "ID workflow не найден для удаления"
    fi
}

# Очистка: Удаление тестового пользователя
cleanup_user() {
    log_info "Очистка: Удаление тестового пользователя..."
    if [[ -n "$TEST_USER_ID" ]]; then
        if api_request "DELETE" "/users/$TEST_USER_ID" "" "204" > /dev/null; then
            log_success "Тестовый пользователь удален"
        else
            log_warning "Не удалось удалить тестового пользователя"
        fi
    else
        log_warning "ID пользователя не найден для удаления"
    fi
}

# Очистка: Удаление тестового Tag
cleanup_tag() {
    log_info "Очистка: Удаление тестового Tag..."
    if [[ -n "$TEST_WORKFLOW_TAG_ID" ]]; then
        if api_request "DELETE" "/tags/$TEST_WORKFLOW_TAG_ID" "" "200" > /dev/null; then
            log_success "Тестовый Tag удален"
        else
            log_warning "Не удалось удалить тестовый Tag"
        fi
    else
        log_info "ID Tag не найден для удаления"
    fi
}
# Основная функция
main() {
    local failed_tests=0
    local total_tests=7

    echo "=========================================="
    echo "N8N API Тестирование"
    echo "=========================================="

    # Проверка окружения
    check_environment
    check_test_user_wf_tag

    # Выполнение тестов
    echo
    echo "Выполнение тестов..."
    echo

    test_health_check || ((failed_tests++))
    test_create_user || ((failed_tests++))
    test_create_workflow_tag || ((failed_tests++))
    test_create_workflow || ((failed_tests++))
    test_activate_workflow || ((failed_tests++))
    test_workflow_execution || ((failed_tests++))
    test_workflow_count || ((failed_tests++))
    test_executions_list || ((failed_tests++))

    # Очистка
    echo
    echo "Очистка ресурсов..."
    cleanup_workflow
    cleanup_user
    cleanup_tag

    # Итоги
    echo
    echo "=========================================="
    echo "Результаты тестирования:"
    echo "Всего тестов: $total_tests"
    echo "Успешных: $((total_tests - failed_tests))"
    echo "Неуспешных: $failed_tests"
    echo "=========================================="

    if [[ $failed_tests -eq 0 ]]; then
        log_success "Все тесты пройдены успешно!"
        exit 0
    else
        log_error "Некоторые тесты не пройдены!"
        log_error "Требуется разобраться в причинах!"
        exit 1
    fi
}

# Обработка сигналов для корректной очистки
trap 'echo; log_warning "Прерывание тестов..."; cleanup_workflow; cleanup_user; exit 130' INT TERM

# Запуск основной функции
main "$@"
