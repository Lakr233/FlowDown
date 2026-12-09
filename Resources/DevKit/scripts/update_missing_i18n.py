#!/usr/bin/env python3
"""
Update missing i18n translations in Localizable.xcstrings.
This script adds missing English localizations and fixes 'new' state translations.
"""

import sys

from i18n_tools import (
    default_file_path,
    load_strings,
    print_update_summary,
    save_strings,
    update_missing_translations,
)

WELCOME_MESSAGE = (
    "**Welcome to FlowDown🐦**, a blazing fast and smooth client app for LLMs with respect of your privacy.\n\n"
    "Use Apple Intelligence or _run local models_ on supported devices. You can also _configure cloud models_ with your own provider.\n\n"
    "💡 For more information, check out [our wiki](https://flowdown.ai/docs/).\n\n"
    "---\n**What to do next?**\n\n"
    "1. Select or _add a new model_, and **create a new conversation**.\n"
    "2. Later, you can go to **Settings** to customize your experience.\n"
    "3. For any issues, feel free to [contact us](https://discord.gg/UHKMRyJcgc).\n\n"
    "✨ **Enjoy your FlowDown experience!**"
)

# Populate this map with explicit translations when introducing new keys.
# Format: {"Key": {"zh-Hans": "示例", "es": "Ejemplo"}}
NEW_STRINGS: dict[str, dict[str, str]] = {
    "Current context:\nYour Name: %@\nUser Locale: %@": {
        "en": "Current context:\nYour Name: %@\nUser Locale: %@",
        "de": "Aktueller Kontext:\nDein Name: %@\nNutzer-Locale: %@",
        "es": "Contexto actual:\nTu nombre: %@\nConfiguración regional: %@",
        "fr": "Contexte actuel :\nVotre nom : %@\nLangue de l’utilisateur : %@",
        "ja": "現在のコンテキスト:\nあなたの名前: %@\nユーザーのロケール: %@",
        "ko": "현재 컨텍스트:\n이름: %@\n사용자 로캘: %@",
        "zh-Hans": "当前上下文：\n你的名称：%@\n用户区域设置：%@",
    },
    "Current Time: %@": {
        "en": "Current Time: %@",
        "de": "Aktuelle Uhrzeit: %@",
        "es": "Hora actual: %@",
        "fr": "Heure actuelle : %@",
        "ja": "現在時刻: %@",
        "ko": "현재 시각: %@",
        "zh-Hans": "当前时间：%@",
    },
    "Search conversations...": {
        "en": "Search conversations...",
        "de": "Unterhaltungen durchsuchen...",
        "es": "Buscar conversaciones...",
        "fr": "Rechercher des conversations...",
        "ja": "会話を検索...",
        "ko": "대화 검색...",
        "zh-Hans": "搜索对话...",
    },
    "%@: %@": {
        "en": "%1$@: %2$@",
        "de": "%1$@: %2$@",
        "es": "%1$@: %2$@",
        "fr": "%1$@ : %2$@",
        "ja": "%1$@: %2$@",
        "ko": "%1$@: %2$@",
        "zh-Hans": "%1$@：%2$@",
    },
    "Duration: %@": {
        "de": "Dauer: %@",
        "es": "Duración: %@",
        "fr": "Durée : %@",
        "ja": "再生時間: %@",
        "ko": "재생 시간: %@",
        "zh-Hans": "时长：%@",
    },
    "Size: %@": {
        "de": "Größe: %@",
        "es": "Tamaño: %@",
        "fr": "Taille : %@",
        "ja": "サイズ: %@",
        "ko": "크기: %@",
        "zh-Hans": "大小：%@",
    },
    "Tools changed. The next reply may take a little longer.": {
        "de": "Tools geändert. Die nächste Antwort kann etwas länger dauern.",
        "es": "Herramientas cambiadas. La próxima respuesta puede tardar un poco más.",
        "fr": "Outils modifiés. La prochaine réponse peut prendre un peu plus de temps.",
        "ja": "ツールが変更されました。次の返信は少し時間がかかる場合があります。",
        "ko": "도구가 변경되었습니다. 다음 답변은 조금 더 오래 걸릴 수 있습니다.",
        "zh-Hans": "工具已更改，下一条回复可能会慢一些。",
    },
    "Require Confirmation": {
        "de": "Bestätigung anfordern",
        "es": "Pedir confirmación",
        "fr": "Demander une confirmation",
        "ja": "確認を求める",
        "ko": "확인 요청",
        "zh-Hans": "需要确认",
    },
    "Asks before tools use your calendar, reminders, or location, and before tools from MCP servers run.": {
        "de": "Fragt nach, bevor Tools deinen Kalender, deine Erinnerungen oder deinen Standort verwenden und bevor Tools von MCP-Servern ausgeführt werden.",
        "es": "Pregunta antes de que las herramientas usen tu calendario, tus recordatorios o tu ubicación, y antes de ejecutar herramientas de servidores MCP.",
        "fr": "Demande votre accord avant que des outils utilisent votre calendrier, vos rappels ou votre position, et avant d’exécuter des outils de serveurs MCP.",
        "ja": "ツールがカレンダー、リマインダー、位置情報を使う前と、MCP サーバーのツールを実行する前に確認します。",
        "ko": "도구가 캘린더, 미리 알림 또는 위치를 사용하기 전과 MCP 서버의 도구를 실행하기 전에 확인합니다.",
        "zh-Hans": "在工具使用你的日历、提醒事项或位置前，以及运行 MCP 服务器的工具前先向你确认。",
    },
    "Authorization": {
        "de": "Autorisierung",
        "es": "Autorización",
        "fr": "Autorisation",
        "ja": "許可",
        "ko": "권한",
        "zh-Hans": "授权",
    },
    "When this is off, tools run without asking, including ones that change your calendar or reminders. Reading web pages never asks.": {
        "de": "Wenn diese Option deaktiviert ist, werden Tools ohne Nachfrage ausgeführt, auch solche, die deinen Kalender oder deine Erinnerungen ändern. Das Lesen von Webseiten fragt nie nach.",
        "es": "Si se desactiva, las herramientas se ejecutan sin preguntar, incluidas las que modifican tu calendario o tus recordatorios. La lectura de páginas web nunca pide confirmación.",
        "fr": "Si cette option est désactivée, les outils s’exécutent sans confirmation, y compris ceux qui modifient votre calendrier ou vos rappels. La lecture de pages web ne demande jamais de confirmation.",
        "ja": "オフにすると、カレンダーやリマインダーを変更するツールも確認なしで実行されます。ウェブページの読み取りは確認しません。",
        "ko": "끄면 캘린더나 미리 알림을 변경하는 도구도 묻지 않고 실행됩니다. 웹 페이지 읽기는 확인하지 않습니다.",
        "zh-Hans": "关闭后，工具会直接运行，包括会更改日历或提醒事项的工具。网页读取从不需要确认。",
    },
    "Importing a database backup will replace all current conversations and cloud model settings. This action cannot be undone.": {
        "de": "Beim Import eines Datenbank-Backups werden alle aktuellen Unterhaltungen und Cloud-Modell-Einstellungen ersetzt. Diese Aktion kann nicht rückgängig gemacht werden.",
        "es": "Importar una copia de seguridad de la base de datos reemplazará todas las conversaciones y configuraciones de modelos en la nube actuales. Esta acción no se puede deshacer.",
        "fr": "L’import d’une sauvegarde de base de données remplacera toutes les conversations et tous les réglages de modèles cloud actuels. Cette action est irréversible.",
        "ja": "データベースバックアップをインポートすると、現在の会話とクラウドモデル設定がすべて置き換わります。この操作は元に戻せません。",
        "ko": "데이터베이스 백업을 가져오면 현재 모든 대화와 클라우드 모델 설정이 대체됩니다. 이 작업은 되돌릴 수 없습니다.",
        "zh-Hans": "导入数据库备份将替换当前的所有对话和云模型设置。此操作无法撤销。",
    },
    "Delete all conversations, models, and other data, but keep settings.": {
        "de": "Alle Unterhaltungen, Modelle und weitere Daten löschen, die Einstellungen aber behalten.",
        "es": "Elimina todas las conversaciones, modelos y demás datos, pero conserva los ajustes.",
        "fr": "Supprime toutes les conversations, modèles et autres données, en conservant les réglages.",
        "ja": "設定は残したまま、すべての会話、モデルなどのデータを削除します。",
        "ko": "설정은 유지하고 모든 대화, 모델 등 데이터를 삭제합니다.",
        "zh-Hans": "删除所有对话、模型等数据，设置保留。",
    },
    "Allow": {
        "de": "Erlauben",
        "es": "Permitir",
        "fr": "Autoriser",
        "ja": "許可",
        "ko": "허용",
        "zh-Hans": "允许",
    },
    "Don’t Allow": {
        "de": "Nicht erlauben",
        "es": "No permitir",
        "fr": "Refuser",
        "ja": "許可しない",
        "ko": "허용 안 함",
        "zh-Hans": "不允许",
    },
    "Show Thinking and Tool Calls": {
        "de": "Denkprozess und Tool-Calls anzeigen",
        "es": "Mostrar razonamiento y llamadas de herramienta",
        "fr": "Afficher la réflexion et les appels d’outil",
        "ja": "思考過程とツールコールを表示",
        "ko": "생각 과정과 도구 호출 표시",
        "zh-Hans": "显示思考过程和工具调用",
    },
    "Show the model's thinking and each tool call as text in the chat while it replies. Trace is still available.": {
        "de": "Zeigt den Denkprozess des Modells und jeden Tool-Call während der Antwort als Text im Chat an. Der Ablauf bleibt weiterhin verfügbar.",
        "es": "Muestra como texto en el chat el razonamiento del modelo y cada llamada de herramienta mientras responde. Proceso sigue disponible.",
        "fr": "Affiche en texte dans la conversation la réflexion du modèle et chaque appel d’outil pendant la réponse. Le Déroulement reste accessible.",
        "ja": "応答中、モデルの思考過程と各ツールコールを会話内にテキストで表示します。トレースも引き続き開けます。",
        "ko": "응답하는 동안 모델의 생각 과정과 각 도구 호출을 대화에 텍스트로 표시합니다. 실행 기록도 그대로 열 수 있습니다.",
        "zh-Hans": "回复时直接在对话里用文字显示模型的思考过程和每次工具调用。过程记录照常可以打开。",
    },
    "Tool call denied.": {
        "de": "Tool-Call abgelehnt.",
        "es": "Llamada de herramienta denegada.",
        "fr": "Appel d’outil refusé.",
        "ja": "ツールコールを拒否しました。",
        "ko": "도구 호출을 거부했습니다.",
        "zh-Hans": "已拒绝此次工具调用。",
    },
    "Stopped after %lld rounds of tool calls.": {
        "de": "Nach %lld Runden von Tool-Calls angehalten.",
        "es": "Se detuvo tras %lld rondas de llamadas de herramienta.",
        "fr": "Arrêté après %lld séries d’appels d’outils.",
        "ja": "ツールコールを %lld 回繰り返したため停止しました。",
        "ko": "도구 호출을 %lld회 반복하여 중지했습니다.",
        "zh-Hans": "工具调用达 %lld 轮后已停止。",
    },
    "The MCP server reported an error.": {
        "de": "Der MCP-Server hat einen Fehler gemeldet.",
        "es": "El servidor MCP informó de un error.",
        "fr": "Le serveur MCP a signalé une erreur.",
        "ja": "MCP サーバーがエラーを返しました。",
        "ko": "MCP 서버에서 오류를 보고했습니다.",
        "zh-Hans": "MCP 服务器报告了错误。",
    },
    "Send": {
        "de": "Senden",
        "es": "Enviar",
        "fr": "Envoyer",
        "ja": "送信",
        "ko": "보내기",
        "zh-Hans": "发送",
    },
    "Executing tool…": {
        "de": "Werkzeug wird ausgeführt…",
        "es": "Ejecutando herramienta…",
        "fr": "Exécution de l’outil…",
        "ja": "ツールを実行中…",
        "ko": "도구 실행 중…",
        "zh-Hans": "正在执行工具…",
    },
    "Executing %lld tools…": {
        "de": "%lld Tools werden ausgeführt…",
        "es": "Ejecutando %lld herramientas…",
        "fr": "Exécution de %lld outils…",
        "ja": "%lld個のツールを実行中…",
        "ko": "도구 %lld개 실행 중…",
        "zh-Hans": "正在执行 %lld 个工具…",
    },
    "Called 1 tool": {
        "de": "1 Tool aufgerufen",
        "es": "Usó 1 herramienta",
        "fr": "A appelé 1 outil",
        "ja": "1個のツールを呼び出しました",
        "ko": "도구 1개 호출함",
        "zh-Hans": "调用了 1 个工具",
    },
    "Called %lld tools": {
        "de": "%lld Tools aufgerufen",
        "es": "Usó %lld herramientas",
        "fr": "A appelé %lld outils",
        "ja": "%lld個のツールを呼び出しました",
        "ko": "도구 %lld개 호출함",
        "zh-Hans": "调用了 %lld 个工具",
    },
    "Thought for 1 second": {
        "de": "1 Sekunde nachgedacht",
        "es": "Pensó durante 1 segundo",
        "fr": "A réfléchi 1 seconde",
        "ja": "1秒間思考しました",
        "ko": "1초 동안 생각함",
        "zh-Hans": "思考了 1 秒",
    },
    "Thought for 1 second and called 1 tool": {
        "de": "1 Sekunde nachgedacht und 1 Tool aufgerufen",
        "es": "Pensó durante 1 segundo y usó 1 herramienta",
        "fr": "A réfléchi 1 seconde et appelé 1 outil",
        "ja": "1秒間思考し、1個のツールを呼び出しました",
        "ko": "1초 동안 생각하고 도구 1개를 호출함",
        "zh-Hans": "思考了 1 秒，调用了 1 次工具",
    },
    "Thought for 1 second and called %lld tools": {
        "de": "1 Sekunde nachgedacht und %lld Tools aufgerufen",
        "es": "Pensó durante 1 segundo y usó %lld herramientas",
        "fr": "A réfléchi 1 seconde et appelé %lld outils",
        "ja": "1秒間思考し、%lld個のツールを呼び出しました",
        "ko": "1초 동안 생각하고 도구 %lld개를 호출함",
        "zh-Hans": "思考了 1 秒，调用了 %lld 次工具",
    },
    "Thought for %lld seconds and called 1 tool": {
        "de": "%lld Sekunden nachgedacht und 1 Tool aufgerufen",
        "es": "Pensó durante %lld segundos y usó 1 herramienta",
        "fr": "A réfléchi %lld secondes et appelé 1 outil",
        "ja": "%lld秒間思考し、1個のツールを呼び出しました",
        "ko": "%lld초 동안 생각하고 도구 1개를 호출함",
        "zh-Hans": "思考了 %lld 秒，调用了 1 次工具",
    },
    "Thought for %lld seconds and called %lld tools": {
        "de": "%lld Sekunden nachgedacht und %lld Tools aufgerufen",
        "es": "Pensó durante %lld segundos y usó %lld herramientas",
        "fr": "A réfléchi %lld secondes et appelé %lld outils",
        "ja": "%lld秒間思考し、%lld個のツールを呼び出しました",
        "ko": "%lld초 동안 생각하고 도구 %lld개를 호출함",
        "zh-Hans": "思考了 %lld 秒，调用了 %lld 次工具",
    },
    "Trace": {
        "de": "Ablauf",
        "es": "Proceso",
        "fr": "Déroulement",
        "ja": "トレース",
        "ko": "실행 기록",
        "zh-Hans": "过程记录",
    },
    "Thoughts": {
        "de": "Gedanken",
        "es": "Razonamiento",
        "fr": "Réflexions",
        "ja": "思考内容",
        "ko": "생각 내용",
        "zh-Hans": "思考内容",
    },
    "View Thoughts": {
        "de": "Gedanken anzeigen",
        "es": "Ver razonamiento",
        "fr": "Afficher les réflexions",
        "ja": "思考内容を表示",
        "ko": "생각 내용 보기",
        "zh-Hans": "查看思考内容",
    },
    "Look Up": {
        "de": "Nachschlagen",
        "es": "Consultar",
        "fr": "Rechercher",
        "ja": "調べる",
        "ko": "찾아보기",
        "zh-Hans": "查询",
    },
    "Share…": {
        "de": "Teilen…",
        "es": "Compartir…",
        "fr": "Partager…",
        "ja": "共有…",
        "ko": "공유…",
        "zh-Hans": "分享…",
    },
    "Thinking…": {
        "de": "Denkt nach…",
        "es": "Pensando…",
        "fr": "Réflexion…",
        "ja": "思考中…",
        "ko": "생각 중…",
        "zh-Hans": "正在思考…",
    },
    "Authorization (Optional)": {
        "de": "Autorisierung (optional)",
        "es": "Autorización (opcional)",
        "fr": "Autorisation (facultatif)",
        "ja": "Authorization（任意）",
        "ko": "Authorization(선택 사항)",
        "zh-Hans": "Authorization（可选）",
    },
    "Bearer token": {
        "de": "Bearer-Token",
        "es": "Token Bearer",
        "fr": "Jeton Bearer",
        "ja": "Bearer トークン",
        "ko": "Bearer 토큰",
        "zh-Hans": "Bearer 令牌",
    },
    "Delete All": {
        "de": "Alle löschen",
        "es": "Eliminar todo",
        "fr": "Tout supprimer",
        "ja": "すべて削除",
        "ko": "모두 삭제",
        "zh-Hans": "全部删除",
    },
    "Edit Authorization (Optional)": {
        "de": "Autorisierung bearbeiten (optional)",
        "es": "Editar autorización (opcional)",
        "fr": "Modifier l’autorisation (facultatif)",
        "ja": "Authorization を編集（任意）",
        "ko": "Authorization 편집(선택 사항)",
        "zh-Hans": "编辑 Authorization（可选）",
    },
    "This token is sent as a Bearer credential in the Authorization header.": {
        "de": "Dieses Token wird als Bearer-Zugangsdaten im Authorization-Header gesendet.",
        "es": "Este token se envía como credencial Bearer en el encabezado Authorization.",
        "fr": "Ce jeton est envoyé comme identifiant Bearer dans l’en-tête Authorization.",
        "ja": "このトークンは Authorization ヘッダーの Bearer 認証情報として送信されます。",
        "ko": "이 토큰은 Authorization 헤더의 Bearer 인증 정보로 전송됩니다.",
        "zh-Hans": "此令牌会作为 Bearer 凭据通过 Authorization 请求头发送。",
    },
    "This token is sent as a Bearer credential in the Authorization header. Leave it blank if the endpoint does not require authentication.": {
        "de": "Dieses Token wird als Bearer-Zugangsdaten im Authorization-Header gesendet. Lassen Sie es leer, wenn der Endpunkt keine Authentifizierung erfordert.",
        "es": "Este token se envía como credencial Bearer en el encabezado Authorization. Déjalo en blanco si el endpoint no requiere autenticación.",
        "fr": "Ce jeton est envoyé comme identifiant Bearer dans l’en-tête Authorization. Laissez-le vide si le point de terminaison ne nécessite pas d’authentification.",
        "ja": "このトークンは Authorization ヘッダーの Bearer 認証情報として送信されます。エンドポイントで認証が不要な場合は空欄にしてください。",
        "ko": "이 토큰은 Authorization 헤더의 Bearer 인증 정보로 전송됩니다. 엔드포인트에 인증이 필요하지 않으면 비워 두세요.",
        "zh-Hans": "此令牌会作为 Bearer 凭据通过 Authorization 请求头发送。如果端点不需要身份验证，请留空。",
    },
    "Would you like to apply the new Authorization token to all models with the same inference endpoint and current token?": {
        "de": "Möchten Sie das neue Autorisierungs-Token auf alle Modelle mit demselben Inferenzendpunkt und dem aktuellen Token anwenden?",
        "es": "¿Quieres aplicar el nuevo token de autorización a todos los modelos con el mismo endpoint de inferencia y el token actual?",
        "fr": "Voulez-vous appliquer le nouveau jeton d’autorisation à tous les modèles ayant le même point de terminaison d’inférence et le jeton actuel ?",
        "ja": "同じ推論エンドポイントと現在のトークンを使用するすべてのモデルに、新しい Authorization トークンを適用しますか？",
        "ko": "동일한 추론 엔드포인트와 현재 토큰을 사용하는 모든 모델에 새 Authorization 토큰을 적용할까요?",
        "zh-Hans": "是否将新的 Authorization 令牌应用到推理端点和当前令牌均相同的所有模型？",
    },
    "Start Date": {
        "de": "Startdatum",
        "es": "Fecha de inicio",
        "fr": "Date de début",
        "ja": "開始日",
        "ko": "시작일",
        "zh-Hans": "开始日期",
    },
    "End Date": {
        "de": "Enddatum",
        "es": "Fecha de fin",
        "fr": "Date de fin",
        "ja": "終了日",
        "ko": "종료일",
        "zh-Hans": "结束日期",
    },
    "Include All-Day Events": {
        "de": "Ganztägige Ereignisse einbeziehen",
        "es": "Incluir eventos de todo el día",
        "fr": "Inclure les événements sur la journée",
        "ja": "終日イベントを含める",
        "ko": "종일 이벤트 포함",
        "zh-Hans": "包括全天事件",
    },
    "Event Data": {
        "de": "Ereignisdaten",
        "es": "Datos del evento",
        "fr": "Données de l’événement",
        "ja": "イベントデータ",
        "ko": "이벤트 데이터",
        "zh-Hans": "事件数据",
    },
    "Locale": {
        "de": "Gebietsschema",
        "es": "Configuración regional",
        "fr": "Paramètres régionaux",
        "ja": "ロケール",
        "ko": "로케일",
        "zh-Hans": "区域设置",
    },
    "Notes": {
        "de": "Notizen",
        "es": "Notas",
        "fr": "Notes",
        "ja": "メモ",
        "ko": "메모",
        "zh-Hans": "备注",
    },
    "Due Date": {
        "de": "Fälligkeitsdatum",
        "es": "Fecha de vencimiento",
        "fr": "Date d’échéance",
        "ja": "期限",
        "ko": "기한",
        "zh-Hans": "到期时间",
    },
    "Priority": {
        "de": "Priorität",
        "es": "Prioridad",
        "fr": "Priorité",
        "ja": "優先度",
        "ko": "우선순위",
        "zh-Hans": "优先级",
    },
    "List": {
        "de": "Liste",
        "es": "Lista",
        "fr": "Liste",
        "ja": "リスト",
        "ko": "목록",
        "zh-Hans": "列表",
    },
    "Reminder ID": {
        "de": "Erinnerungs-ID",
        "es": "ID del recordatorio",
        "fr": "ID du rappel",
        "ja": "リマインダー ID",
        "ko": "미리 알림 ID",
        "zh-Hans": "提醒事项 ID",
    },
    "Status": {
        "de": "Status",
        "es": "Estado",
        "fr": "Statut",
        "ja": "ステータス",
        "ko": "상태",
        "zh-Hans": "状态",
    },
    "Earliest Due Date": {
        "de": "Fällig ab",
        "es": "Vence desde",
        "fr": "Échéance à partir du",
        "ja": "最も早い期限",
        "ko": "가장 이른 기한",
        "zh-Hans": "最早到期时间",
    },
    "Latest Due Date": {
        "de": "Fällig bis",
        "es": "Vence hasta",
        "fr": "Échéance jusqu’au",
        "ja": "最も遅い期限",
        "ko": "가장 늦은 기한",
        "zh-Hans": "最晚到期时间",
    },
    "Earliest Alert": {
        "de": "Hinweis ab",
        "es": "Aviso desde",
        "fr": "Alerte à partir du",
        "ja": "最も早い通知",
        "ko": "가장 이른 알림",
        "zh-Hans": "最早提醒时间",
    },
    "Latest Alert": {
        "de": "Hinweis bis",
        "es": "Aviso hasta",
        "fr": "Alerte jusqu’au",
        "ja": "最も遅い通知",
        "ko": "가장 늦은 알림",
        "zh-Hans": "最晚提醒时间",
    },
    "Earliest Completion Date": {
        "de": "Erledigt ab",
        "es": "Completado desde",
        "fr": "Terminé à partir du",
        "ja": "最も早い完了日",
        "ko": "가장 이른 완료일",
        "zh-Hans": "最早完成时间",
    },
    "Latest Completion Date": {
        "de": "Erledigt bis",
        "es": "Completado hasta",
        "fr": "Terminé jusqu’au",
        "ja": "最も遅い完了日",
        "ko": "가장 늦은 완료일",
        "zh-Hans": "最晚完成时间",
    },
    "Clear Notes": {
        "de": "Notizen entfernen",
        "es": "Quitar notas",
        "fr": "Supprimer les notes",
        "ja": "メモを消去",
        "ko": "메모 지우기",
        "zh-Hans": "清除备注",
    },
    "Clear Due Date": {
        "de": "Fälligkeitsdatum entfernen",
        "es": "Quitar fecha de vencimiento",
        "fr": "Supprimer l’échéance",
        "ja": "期限を消去",
        "ko": "기한 지우기",
        "zh-Hans": "清除到期时间",
    },
    "Clear Priority": {
        "de": "Priorität entfernen",
        "es": "Quitar prioridad",
        "fr": "Supprimer la priorité",
        "ja": "優先度を消去",
        "ko": "우선순위 지우기",
        "zh-Hans": "清除优先级",
    },
    "Yes": {
        "de": "Ja",
        "es": "Sí",
        "fr": "Oui",
        "ja": "はい",
        "ko": "예",
        "zh-Hans": "是",
    },
    "No": {
        "de": "Nein",
        "es": "No",
        "fr": "Non",
        "ja": "いいえ",
        "ko": "아니요",
        "zh-Hans": "否",
    },
    "Apple Intelligence Models": {
        "de": "Apple Intelligence Modelle",
        "es": "Modelos de Apple Intelligence",
        "fr": "Modèles Apple Intelligence",
        "ja": "Apple Intelligence モデル",
        "ko": "Apple Intelligence 모델",
        "zh-Hans": "Apple 智能模型",
    },
    "Local (Apple Intelligence Model)": {
        "en": "Local",
        "de": "Lokal",
        "es": "Local",
        "fr": "Local",
        "ja": "ローカル",
        "ko": "로컬",
        "zh-Hans": "本机",
    },
    "Private Cloud Compute": {
        "de": "Private Cloud Compute",
        "es": "Private Cloud Compute",
        "fr": "Private Cloud Compute",
        "ja": "Private Cloud Compute",
        "ko": "Private Cloud Compute",
        "zh-Hans": "Private Cloud Compute",
    },
    "Runs entirely on this device. Works offline, and your conversations never leave it.": {
        "de": "Läuft vollständig auf diesem Gerät. Funktioniert offline, und deine Unterhaltungen verlassen es nie.",
        "es": "Funciona por completo en este dispositivo. Se puede usar sin conexión y tus conversaciones nunca salen de él.",
        "fr": "Fonctionne entièrement sur cet appareil. Utilisable hors ligne, vos conversations ne le quittent jamais.",
        "ja": "すべてこのデバイス上で動作します。オフラインでも使え、会話がデバイスの外に出ることはありません。",
        "ko": "이 기기에서만 실행됩니다. 오프라인에서도 사용할 수 있으며 대화가 기기 밖으로 나가지 않습니다.",
        "zh-Hans": "完全在这台设备上运行，不联网也能用，对话不会离开设备。",
    },
    "A larger model running on Apple's private cloud. Apple doesn't store your requests. Needs an internet connection and has a daily limit.": {
        "de": "Ein größeres Modell, das in Apples privater Cloud läuft. Apple speichert deine Anfragen nicht. Benötigt eine Internetverbindung und hat ein Tageslimit.",
        "es": "Un modelo más grande que funciona en la nube privada de Apple. Apple no guarda tus solicitudes. Necesita conexión a internet y tiene un límite diario.",
        "fr": "Un modèle plus puissant qui fonctionne sur le cloud privé d'Apple. Apple ne conserve pas vos requêtes. Nécessite une connexion Internet et a une limite quotidienne.",
        "ja": "Apple のプライベートクラウドで動作する、より大きなモデルです。リクエストが Apple に保存されることはありません。インターネット接続が必要で、1日の上限があります。",
        "ko": "Apple의 프라이빗 클라우드에서 실행되는 더 큰 모델입니다. Apple은 요청을 저장하지 않습니다. 인터넷 연결이 필요하며 일일 한도가 있습니다.",
        "zh-Hans": "在苹果私有云上运行的更大模型，苹果不会保存你的请求。需要联网，有每日额度。",
    },
    "Apple Intelligence models are built into your system. No API key or setup needed. Models you turn on here appear in the model menu.": {
        "de": "Apple Intelligence Modelle sind in dein System integriert. Kein API-Schlüssel und keine Einrichtung nötig. Hier aktivierte Modelle erscheinen im Modellmenü.",
        "es": "Los modelos de Apple Intelligence vienen integrados en tu sistema. No necesitas clave API ni configuración. Los modelos que actives aquí aparecen en el menú de modelos.",
        "fr": "Les modèles Apple Intelligence sont intégrés à votre système. Aucune clé API ni configuration requise. Les modèles activés ici apparaissent dans le menu des modèles.",
        "ja": "Apple Intelligence のモデルはシステムに組み込まれています。API キーや設定は不要です。ここでオンにしたモデルがモデルメニューに表示されます。",
        "ko": "Apple Intelligence 모델은 시스템에 내장되어 있습니다. API 키나 설정이 필요 없습니다. 여기서 켠 모델이 모델 메뉴에 나타납니다.",
        "zh-Hans": "Apple 智能模型由系统自带，不用填 API 密钥，也不用另外设置。在这里打开的模型会出现在模型菜单里。",
    },
    "Requires iOS 27 or later.": {
        "de": "Erfordert iOS 27 oder neuer.",
        "es": "Requiere iOS 27 o posterior.",
        "fr": "Nécessite iOS 27 ou version ultérieure.",
        "ja": "iOS 27 以降が必要です。",
        "ko": "iOS 27 이상이 필요합니다.",
        "zh-Hans": "需要 iOS 27 或更高版本。",
    },
    "Requires macOS 27 or later.": {
        "de": "Erfordert macOS 27 oder neuer.",
        "es": "Requiere macOS 27 o posterior.",
        "fr": "Nécessite macOS 27 ou version ultérieure.",
        "ja": "macOS 27 以降が必要です。",
        "ko": "macOS 27 이상이 필요합니다.",
        "zh-Hans": "需要 macOS 27 或更高版本。",
    },
    "Not available on this device.": {
        "de": "Auf diesem Gerät nicht verfügbar.",
        "es": "No disponible en este dispositivo.",
        "fr": "Non disponible sur cet appareil.",
        "ja": "このデバイスでは利用できません。",
        "ko": "이 기기에서는 사용할 수 없습니다.",
        "zh-Hans": "此设备不支持。",
    },
    "Not available right now: %@": {
        "de": "Derzeit nicht verfügbar: %@",
        "es": "No disponible ahora: %@",
        "fr": "Indisponible pour le moment : %@",
        "ja": "現在利用できません：%@",
        "ko": "지금은 사용할 수 없습니다: %@",
        "zh-Hans": "暂时无法使用：%@",
    },
    "You're offline. This model needs an internet connection.": {
        "de": "Du bist offline. Dieses Modell braucht eine Internetverbindung.",
        "es": "Sin conexión. Este modelo necesita conexión a internet.",
        "fr": "Vous êtes hors ligne. Ce modèle nécessite une connexion Internet.",
        "ja": "オフラインです。このモデルにはインターネット接続が必要です。",
        "ko": "오프라인 상태입니다. 이 모델은 인터넷 연결이 필요합니다.",
        "zh-Hans": "当前没有网络，这个模型需要联网才能使用。",
    },
    "Today's limit reached. Resets at %@.": {
        "de": "Tageslimit erreicht. Wird um %@ zurückgesetzt.",
        "es": "Límite de hoy alcanzado. Se restablece a las %@.",
        "fr": "Limite du jour atteinte. Réinitialisation à %@.",
        "ja": "今日の上限に達しました。%@ にリセットされます。",
        "ko": "오늘 한도에 도달했습니다. %@에 초기화됩니다.",
        "zh-Hans": "今天的额度已用完，%@ 重置。",
    },
    "Today's limit reached. Try again tomorrow.": {
        "de": "Tageslimit erreicht. Versuche es morgen erneut.",
        "es": "Límite de hoy alcanzado. Inténtalo mañana.",
        "fr": "Limite du jour atteinte. Réessayez demain.",
        "ja": "今日の上限に達しました。明日もう一度お試しください。",
        "ko": "오늘 한도에 도달했습니다. 내일 다시 시도하세요.",
        "zh-Hans": "今天的额度已用完，明天再试。",
    },
    "Private Cloud Compute isn't responding. Try again in a moment.": {
        "de": "Private Cloud Compute antwortet nicht. Versuche es gleich noch einmal.",
        "es": "Private Cloud Compute no responde. Inténtalo de nuevo en un momento.",
        "fr": "Private Cloud Compute ne répond pas. Réessayez dans un instant.",
        "ja": "Private Cloud Compute が応答していません。しばらくしてからもう一度お試しください。",
        "ko": "Private Cloud Compute가 응답하지 않습니다. 잠시 후 다시 시도하세요.",
        "zh-Hans": "Private Cloud Compute 没有响应，请稍后再试。",
    },
    WELCOME_MESSAGE: {
        "de": (
            "**Willkommen bei FlowDown🐦**, einer blitzschnellen und flüssigen Client-App für LLMs, die deine Privatsphäre respektiert.\n\n"
            "Verwende Apple Intelligence oder führe auf unterstützten Geräten _lokale Modelle_ aus. Du kannst außerdem _Cloud-Modelle_ mit deinem eigenen Anbieter konfigurieren.\n\n"
            "💡 Weitere Infos findest du in [unserem Wiki](https://flowdown.ai/docs/).\n\n"
            "---\n**Was als Nächstes?**\n\n"
            "1. Wähle oder _füge ein neues Modell hinzu_ und **erstelle eine neue Unterhaltung**.\n"
            "2. Später kannst du in den **Einstellungen** dein Erlebnis anpassen.\n"
            "3. Bei Fragen: [kontaktiere uns](https://discord.gg/UHKMRyJcgc).\n\n"
            "✨ **Viel Spaß mit FlowDown!**"
        ),
        "es": (
            "**Bienvenido a FlowDown🐦**, una app de cliente para LLMs rápida y fluida que respeta tu privacidad.\n\n"
            "Usa Apple Intelligence o _ejecuta modelos locales_ en dispositivos compatibles. También puedes _configurar modelos en la nube_ con tu propio proveedor.\n\n"
            "💡 Para más información, consulta [nuestra wiki](https://flowdown.ai/docs/).\n\n"
            "---\n**¿Qué hacer a continuación?**\n\n"
            "1. Selecciona o _añade un modelo nuevo_ y **crea una conversación nueva**.\n"
            "2. Luego puedes ir a **Ajustes** para personalizar tu experiencia.\n"
            "3. Si tienes alguna duda, [contáctanos](https://discord.gg/UHKMRyJcgc).\n\n"
            "✨ **¡Disfruta la experiencia FlowDown!**"
        ),
        "fr": (
            "**Bienvenue sur FlowDown🐦**, une application cliente ultra-rapide et fluide pour les LLMs, respectueuse de votre vie privée.\n\n"
            "Utilisez Apple Intelligence ou _exécutez des modèles locaux_ sur les appareils compatibles. Vous pouvez aussi _configurer des modèles cloud_ avec votre propre fournisseur.\n\n"
            "💡 Pour en savoir plus, consultez [notre wiki](https://flowdown.ai/docs/).\n\n"
            "---\n**Que faire ensuite ?**\n\n"
            "1. Sélectionnez ou _ajoutez un nouveau modèle_, puis **créez une nouvelle conversation**.\n"
            "2. Plus tard, vous pourrez aller dans **Réglages** pour personnaliser votre expérience.\n"
            "3. Pour tout problème, [contactez-nous](https://discord.gg/UHKMRyJcgc).\n\n"
            "✨ **Profitez de votre expérience FlowDown !**"
        ),
        "ja": (
            "**FlowDown🐦 へようこそ**。プライバシーを重視した高速で滑らかな LLM クライアントです。\n\n"
            "Apple Intelligence を使用するか、対応デバイス上で _ローカルモデルを実行_ できます。また、独自のプロバイダで _クラウドモデルを設定_ することもできます。\n\n"
            "💡 詳細は[ウィキ](https://flowdown.ai/docs/)をご覧ください。\n\n"
            "---\n**次にやること**\n\n"
            "1. _新しいモデルを選ぶ/追加_ して **新しい会話を作成**。\n"
            "2. あとで **設定** から体験をカスタマイズ。\n"
            "3. 問題があれば[お問い合わせ](https://discord.gg/UHKMRyJcgc)。\n\n"
            "✨ **FlowDown をお楽しみください！**"
        ),
        "ko": (
            "**FlowDown🐦에 오신 것을 환영합니다.** 빠르고 부드러운 LLM 클라이언트로 개인정보를 존중합니다.\n\n"
            "Apple Intelligence를 사용하거나 지원되는 기기에서 _로컬 모델을 실행_하세요. 자체 제공업체로 _클라우드 모델을 설정_할 수도 있습니다.\n\n"
            "💡 더 자세한 정보는 [위키](https://flowdown.ai/docs/)를 확인하세요.\n\n"
            "---\n**다음에 무엇을 할까요?**\n\n"
            "1. 모델을 선택하거나 _새 모델을 추가_하고 **새 대화를 만드세요.**\n"
            "2. 나중에 **설정**에서 경험을 맞춤화할 수 있습니다.\n"
            "3. 문제가 있으면 언제든지 [문의하기](https://discord.gg/UHKMRyJcgc)로 연락하세요.\n\n"
            "✨ **FlowDown을 마음껏 즐겨보세요!**"
        ),
        "zh-Hans": (
            "**欢迎使用浮望 🐦**，一款注重隐私、极速流畅且轻量高效的 LLM 客户端。\n\n"
            "你可以使用 Apple 智能，或在支持的设备上 _运行本地模型_。也可以使用自己的服务提供商 _配置云端模型_。\n\n"
            "💡 更多信息，请查阅[用户手册](https://flowdown.ai/docs/)。\n\n"
            "---\n**接下来可以做些什么？**\n\n"
            "1.  _选择或添加新模型_，然后 **开始一个新对话**。\n"
            "2.  之后，你可以前往 **设置** 来自定义你的使用体验。\n"
            "3.  若有任何疑问反馈或建议，欢迎[联系我们](https://discord.gg/UHKMRyJcgc)。\n\n"
            "✨ **祝你使用愉快！**"
        ),
    },
    "Try Recovering Database": {
        "de": "Wiederherstellung der Datenbank versuchen",
        "es": "Intentar recuperar la base de datos",
        "fr": "Essayer de récupérer la base de données",
        "ja": "データベースの復元を試す",
        "ko": "데이터베이스 복구 시도",
        "zh-Hans": "尝试恢复数据库",
    },
    "Recover a database that FlowDown set aside because it couldn't open it.": {
        "de": "Eine Datenbank wiederherstellen, die FlowDown beiseitegelegt hat, weil sie sich nicht öffnen ließ.",
        "es": "Recupera una base de datos que FlowDown apartó porque no pudo abrirla.",
        "fr": "Récupérez une base de données que FlowDown a mise de côté faute de pouvoir l’ouvrir.",
        "ja": "FlowDown が開けなかったために退避したデータベースを復元します。",
        "ko": "FlowDown이 열 수 없어 따로 보관해 둔 데이터베이스를 복구합니다.",
        "zh-Hans": "恢复浮望因无法打开而另行保存的数据库。",
    },
    "When FlowDown can't open its database, it sets the database aside and starts with an empty one. Recovering a database replaces the current data, which is kept aside on this device, not deleted.": {
        "de": "Wenn FlowDown seine Datenbank nicht öffnen kann, legt es sie beiseite und beginnt mit einer leeren. Das Wiederherstellen einer Datenbank ersetzt die aktuellen Daten; diese werden auf diesem Gerät aufbewahrt und nicht gelöscht.",
        "es": "Cuando FlowDown no puede abrir su base de datos, la aparta y empieza con una vacía. Recuperar una base de datos reemplaza los datos actuales, que se guardan aparte en este dispositivo y no se eliminan.",
        "fr": "Lorsque FlowDown ne peut pas ouvrir sa base de données, il la met de côté et repart d’une base vide. Récupérer une base de données remplace les données actuelles, qui sont conservées à part sur cet appareil et non supprimées.",
        "ja": "FlowDown はデータベースを開けないとき、そのデータベースを退避して空のデータベースで起動します。データベースを復元すると現在のデータが置き換えられます。現在のデータは削除されず、このデバイスに別途保管されます。",
        "ko": "FlowDown은 데이터베이스를 열 수 없으면 해당 데이터베이스를 따로 보관하고 빈 데이터베이스로 시작합니다. 데이터베이스를 복구하면 현재 데이터가 대체되며, 현재 데이터는 삭제되지 않고 이 기기에 따로 보관됩니다.",
        "zh-Hans": "浮望无法打开数据库时，会将其另行保存，并以空数据库启动。恢复数据库会替换当前数据，当前数据会另行保存在这台设备上，不会删除。",
    },
    "No database to recover.": {
        "de": "Keine Datenbank zum Wiederherstellen.",
        "es": "No hay ninguna base de datos para recuperar.",
        "fr": "Aucune base de données à récupérer.",
        "ja": "復元できるデータベースはありません。",
        "ko": "복구할 데이터베이스가 없습니다.",
        "zh-Hans": "没有可恢复的数据库。",
    },
    "Checking...": {
        "de": "Wird geprüft...",
        "es": "Comprobando...",
        "fr": "Vérification...",
        "ja": "確認中...",
        "ko": "확인 중...",
        "zh-Hans": "正在检查...",
    },
    "Unable to Open This Database": {
        "de": "Diese Datenbank kann nicht geöffnet werden",
        "es": "No se puede abrir esta base de datos",
        "fr": "Impossible d’ouvrir cette base de données",
        "ja": "このデータベースを開けません",
        "ko": "이 데이터베이스를 열 수 없음",
        "zh-Hans": "无法打开此数据库",
    },
    "This database is damaged or isn't a FlowDown database. Nothing was changed.": {
        "de": "Diese Datenbank ist beschädigt oder keine FlowDown-Datenbank. Es wurde nichts geändert.",
        "es": "Esta base de datos está dañada o no es una base de datos de FlowDown. No se ha cambiado nada.",
        "fr": "Cette base de données est endommagée ou n’est pas une base de données FlowDown. Rien n’a été modifié.",
        "ja": "このデータベースは破損しているか、FlowDown のデータベースではありません。何も変更されていません。",
        "ko": "이 데이터베이스는 손상되었거나 FlowDown 데이터베이스가 아닙니다. 아무것도 변경되지 않았습니다.",
        "zh-Hans": "此数据库已损坏或不是浮望的数据库。未做任何更改。",
    },
    "Recover This Database?": {
        "de": "Diese Datenbank wiederherstellen?",
        "es": "¿Recuperar esta base de datos?",
        "fr": "Récupérer cette base de données ?",
        "ja": "このデータベースを復元しますか？",
        "ko": "이 데이터베이스를 복구할까요?",
        "zh-Hans": "恢复此数据库？",
    },
    "It replaces the current data, which is kept aside on this device, not deleted. The app will close afterward. Open it again to finish.": {
        "de": "Sie ersetzt die aktuellen Daten; diese werden auf diesem Gerät aufbewahrt und nicht gelöscht. Die App wird danach beendet. Öffne sie erneut, um den Vorgang abzuschließen.",
        "es": "Reemplaza los datos actuales, que se guardan aparte en este dispositivo y no se eliminan. La app se cerrará después. Ábrela de nuevo para terminar.",
        "fr": "Elle remplace les données actuelles, qui sont conservées à part sur cet appareil et non supprimées. L’app se fermera ensuite. Rouvrez-la pour terminer.",
        "ja": "現在のデータが置き換えられます。現在のデータは削除されず、このデバイスに別途保管されます。完了後、アプリは終了します。もう一度開くと復元が完了します。",
        "ko": "현재 데이터가 대체되며, 현재 데이터는 삭제되지 않고 이 기기에 따로 보관됩니다. 완료 후 앱이 종료됩니다. 앱을 다시 열면 복구가 완료됩니다.",
        "zh-Hans": "这会替换当前数据，当前数据会另行保存在这台设备上，不会删除。完成后应用会关闭，再次打开即可完成恢复。",
    },
    "Recover": {
        "de": "Wiederherstellen",
        "es": "Recuperar",
        "fr": "Récupérer",
        "ja": "復元",
        "ko": "복구",
        "zh-Hans": "恢复",
    },
    "Recovering...": {
        "de": "Wird wiederhergestellt...",
        "es": "Recuperando...",
        "fr": "Récupération...",
        "ja": "復元中...",
        "ko": "복구 중...",
        "zh-Hans": "正在恢复...",
    },
    "Content Width": {
        "de": "Inhaltsbreite",
        "es": "Ancho del contenido",
        "fr": "Largeur du contenu",
        "ja": "コンテンツの幅",
        "ko": "콘텐츠 너비",
        "zh-Hans": "内容宽度",
    },
    "Adjust the width of messages and the input box in conversations.": {
        "de": "Passe die Breite der Nachrichten und des Eingabefelds in Unterhaltungen an.",
        "es": "Ajusta el ancho de los mensajes y del cuadro de entrada en las conversaciones.",
        "fr": "Ajustez la largeur des messages et de la zone de saisie dans les conversations.",
        "ja": "会話内のメッセージと入力欄の幅を調整します。",
        "ko": "대화의 메시지와 입력창 너비를 조정합니다.",
        "zh-Hans": "调整对话中消息和输入框的宽度。",
    },
    "Compact": {
        "de": "Kompakt",
        "es": "Compacto",
        "fr": "Compact",
        "ja": "コンパクト",
        "ko": "컴팩트",
        "zh-Hans": "紧凑",
    },
    "Relaxed": {
        "de": "Großzügig",
        "es": "Amplio",
        "fr": "Aéré",
        "ja": "ゆったり",
        "ko": "여유롭게",
        "zh-Hans": "宽松",
    },
    "Pull down for new conversation": {
        "de": "Nach unten ziehen für neue Unterhaltung",
        "es": "Desliza hacia abajo para una nueva conversación",
        "fr": "Tirez vers le bas pour une nouvelle conversation",
        "ja": "下に引っ張って新規会話",
        "ko": "아래로 당겨서 새 대화 시작",
        "zh-Hans": "下拉新建对话",
    },
    "Release for new conversation": {
        "de": "Loslassen für neue Unterhaltung",
        "es": "Suelta para una nueva conversación",
        "fr": "Relâchez pour une nouvelle conversation",
        "ja": "指を離して新規会話",
        "ko": "놓으면 새 대화 시작",
        "zh-Hans": "松手新建对话",
    },
    "Already in a new conversation": {
        "de": "Bereits in einer neuen Unterhaltung",
        "es": "Ya estás en una conversación nueva",
        "fr": "Déjà dans une nouvelle conversation",
        "ja": "すでに新規会話です",
        "ko": "이미 새 대화입니다",
        "zh-Hans": "已经是新对话了",
    },
    "View previous versions (%lld)": {
        "en": "View previous versions (%lld)",
        "de": "Vorherige Versionen anzeigen (%lld)",
        "es": "Ver versiones anteriores (%lld)",
        "fr": "Voir les versions précédentes (%lld)",
        "ja": "以前のバージョンを表示 (%lld)",
        "ko": "이전 버전 보기 (%lld)",
        "zh-Hans": "查看之前的版本 (%lld)",
    },
    "Previous Versions": {
        "en": "Previous Versions",
        "de": "Vorherige Versionen",
        "es": "Versiones anteriores",
        "fr": "Versions précédentes",
        "ja": "以前のバージョン",
        "ko": "이전 버전",
        "zh-Hans": "之前的版本",
    },
    "Use This Version": {
        "en": "Use This Version",
        "de": "Diese Version verwenden",
        "es": "Usar esta versión",
        "fr": "Utiliser cette version",
        "ja": "このバージョンに戻す",
        "ko": "이 버전 사용",
        "zh-Hans": "换回此版本",
    },
    "Switching to a previous version invalidates the inference cache for this conversation.": {
        "en": "Switching to a previous version invalidates the inference cache for this conversation.",
        "de": "Beim Wechseln zu einer vorherigen Version geht der Inferenz-Cache dieser Unterhaltung verloren.",
        "es": "Cambiar a una versión anterior invalida la caché de inferencia de esta conversación.",
        "fr": "Revenir à une version précédente invalide le cache d’inférence de cette conversation.",
        "ja": "以前のバージョンに切り替えると、この会話の推論キャッシュは無効になります。",
        "ko": "이전 버전으로 전환하면 이 대화의 추론 캐시가 무효화됩니다.",
        "zh-Hans": "切换到之前的版本会导致当前对话的推理缓存失效。",
    },
}

if __name__ == "__main__":
    file_path = sys.argv[1] if len(sys.argv) > 1 else default_file_path()

    data = load_strings(file_path)
    counts = update_missing_translations(
        data,
        new_strings=NEW_STRINGS,
    )
    save_strings(file_path, data)

    print_update_summary(file_path, counts)
