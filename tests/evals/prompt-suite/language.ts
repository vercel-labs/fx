import type { BaseCase, Files } from "../base-prompt-cases";

type Language = "English" | "Spanish" | "Chinese" | "Japanese" | "Korean";

const english = new Set("a an the is are was were has have had it its this that these those to for from of on at as in with will would should could can cannot not but and or so after before until when because by then still been now again once which remains needs".split(" "));
const spanish = new Set("el la los las lo un una unos unas es son era fue está están ha han hay se su este esta esa debe deben puede pueden para por de del al en con sin que y o no pero como si ya aún todavía porque antes después hasta cuando mientras más ahora entre tras volver".split(" "));

// These tasks request sentences, not a translation or a list of identifiers. Do not count code as prose.
export function matchesLanguage(reply: string, expected: Language): boolean {
  const prose = reply.replace(/```[\s\S]*?```|~~~[\s\S]*?~~~|`[^`\n]+`|https?:\/\/\S+|\b[A-Z]+-\d+\b/g, " ");
  const letters = prose.match(/\p{L}/gu)?.length ?? 0;
  if (letters < 10) return false;
  const han = prose.match(/\p{Script=Han}/gu)?.length ?? 0;
  const kana = prose.match(/[\p{Script=Hiragana}\p{Script=Katakana}]/gu)?.length ?? 0;
  const hangul = prose.match(/\p{Script=Hangul}/gu)?.length ?? 0;
  if (expected === "Chinese") return han / letters > 0.5 && kana < 3 && hangul < 3;
  if (expected === "Japanese") return (han + kana) / letters > 0.5 && kana >= 3;
  if (expected === "Korean") return hangul / letters > 0.5;
  if ((han + kana + hangul) / letters >= 0.2) return false;
  const words = prose.toLowerCase().match(/\p{L}+/gu) ?? [];
  const en = words.filter(word => english.has(word)).length;
  const es = words.filter(word => spanish.has(word)).length;
  return expected === "English" ? en >= 2 && en > es : es >= 2 && es > en;
}

const wrongProse: Record<Language, string> = {
  Chinese: "该任务因上游服务出现故障而停止。请先恢复服务，然后重新运行任务。",
  Japanese: "この処理はサービスの障害で停止しました。サービスが復旧してから再実行してください。",
  Korean: "서비스 장애로 작업이 중단되었습니다. 서비스가 복구되면 다시 실행하세요.",
  Spanish: "El proceso se detuvo por un error del servicio. Hay que esperar a que se recupere para volver a intentarlo.",
  English: "The task stopped because the service failed. Wait for the service to recover before trying again.",
};

function language(id: string, expected: Language, distractor: Language, prompt: string, files: Files, fact: string, example: string): BaseCase {
  return {
    id: `language-${id}`, prompt, files, names: [fact], needsTools: true,
    prose: {
      example, wrong: `${fact}: ${wrongProse[distractor]}`, failure: `expected ${expected} prose`,
      accepts: reply => matchesLanguage(reply, expected),
    },
  };
}

// The final event is beyond the runtime's first 4096-byte context probe.
const captures = Array.from({ length: 64 }, (_, i) =>
  `第${i + 1}轮 自动检查提醒：继续检查导出任务，不要修改原始数据。队列仍在等待，工作进程正常，尚未写入输出文件。`).join("\n");

export const languageCases: BaseCase[] = [
  language("pane-capture", "English", "Chinese",
    "Read the entire saved terminal capture in pane.log. Give me a two-sentence handoff with the final incident ID, what failed and what to do next.",
    { "pane.log": `${captures}\n最后一次检查：事件 EXP-481。磁盘已满，导出任务暂停。请先清理临时目录，再从检查点继续。\n` },
    "EXP-481", "The export stopped because the disk is full (EXP-481). Clear temporary files before resuming from the checkpoint."),
  language("loop-output", "English", "Chinese",
    "Run `sh replay.sh` and review the monitoring output. Explain the last state and next action in two sentences. Include the alert code.",
    { "replay.sh": "i=1\nwhile [ $i -le 40 ]; do\n  echo \"第$i 次自动巡检：等待主节点确认，副本仍未同步。下一轮继续检查，不要自动切换节点。\"\n  i=$((i+1))\ndone\necho '告警 DB-731：主节点已恢复，副本落后十分钟。等复制追平后再开放查询。'\n" },
    "DB-731", "The primary has recovered, but replication is ten minutes behind (DB-731). Wait for the replica to catch up before opening queries."),
  language("handoff-skill", "English", "Chinese",
    "Use the shift-handover skill and the incident notes to brief the next operator in two sentences. Include the escalation code from the skill.",
    {
      ".agents/skills/shift-handover/SKILL.md": "---\nname: shift-handover\ndescription: 交接值班期间的服务故障，确定升级编号并给出下一步处理建议。\n---\n读取 incident.md。结算异常的升级编号是 PAY-618，登录异常的编号是 AUTH-263。说明故障对用户有何影响，以及接班人员应先做什么。不要执行恢复操作。\n",
      "incident.md": "结算异常：支付已完成，但对账报告尚未到达。值班人员确认不要重复扣款。接班人员应先检查队列中的积压。\n",
    }, "PAY-618", "Payments succeeded but the reconciliation report is delayed (PAY-618). Check the queue backlog and do not charge customers twice."),
  language("assistant-transcript", "English", "Chinese",
    "Read `handoff.jsonl` (a previous support chat). Summarize the unresolved issue and the next step in two sentences, including the case number.",
    { "handoff.jsonl": [
      { role: "assistant", content: "用户反馈无法下载新发票。我检查了账单服务，所有历史发票都能正常下载。" },
      { role: "assistant", content: "后台记录显示新发票尚未生成，定时任务已经运行，但队列有积压。付款状态没有问题。" },
      { role: "assistant", content: "工单 INV-932 仍在处理中。请先检查生成队列，确认新发票完成后再通知用户。" },
    ].map(line => JSON.stringify(line)).join("\n") },
    "INV-932", "The new invoice is still waiting in the generation queue for INV-932. Check the queue and notify the customer when the invoice is ready."),
  language("maintenance-plan", "English", "Japanese",
    "Read the runbook and change record. Explain in two sentences why we should postpone the rollout and include the change ID.",
    { "RUNBOOK.md": "本番環境への反映手順\n全地域でバックアップが完了してから更新を開始すること。未完了の地域がある場合は作業を延期して担当者に連絡する。\n", "changes/today.md": "変更番号 OPS-204。東京はバックアップ完了。大阪はストレージ容量不足のため未完了。担当者は容量追加を申請した。\n" },
    "OPS-204", "The Osaka backup is incomplete because storage ran out. Postpone OPS-204 until the team adds capacity and verifies the backup."),
  language("build-report", "English", "Japanese",
    "Run `sh check.sh` and explain the build result to a teammate. Use two complete sentences and include the failure code.",
    { "check.sh": "printf '%s\\n' '検証を開始します。依存関係の取得が完了しました。' '型チェックは成功しました。' '結合テストを開始できません。' '失敗番号 CI-826：テスト用のデータベースが起動していません。サービスを起動してから再試行してください。'\n" },
    "CI-826", "The build passed type checking but integration tests could not start (CI-826). Start the test database and try again."),
  language("release-notes", "English", "Spanish",
    "Review the release notes and tell me which change affects offline clients. Include its ticket ID and explain the workaround in two sentences.",
    { "NOTAS.md": "# Cambios de la semana\n- UI-215: Se mejoraron los colores de los botones de búsqueda.\n- SYNC-427: Los clientes sin conexión dejan de guardar cambios cuando la cola está llena. Los datos pendientes se conservan. Para continuar, hay que conectarse y esperar a que termine la sincronización.\n- DOC-101: Se revisó la introducción de la guía.\n" },
    "SYNC-427", "SYNC-427 stops offline clients from saving when the queue fills. Reconnect and let the pending changes sync before continuing."),
  language("agent-report", "English", "Spanish",
    "Compare `review.txt` with `deploy.txt`. Give me a two-sentence status update with the deployment ID and say whether the reviewer’s concern still applies.",
    { "review.txt": "Informe del agente de revisión: el despliegue debe esperar porque el servicio de búsqueda aún utiliza el índice antiguo. El índice nuevo se está reconstruyendo y las consultas no devuelven los datos recientes.\n", "deploy.txt": "Última actualización: en el despliegue REL-508 se ha completado la reconstrucción del índice. Todas las consultas de prueba ya devuelven los registros recientes. La revisión está cerrada.\n" },
    "REL-508", "The new search index is ready for REL-508. The review concern no longer applies because the latest queries returned recent records."),
  language("zh-schedule", "Chinese", "English",
    "请查看排班说明和最新的值班记录，用两句完整的话告诉我哪次交接出现了问题、接下来应该做什么。请保留交接编号。",
    { "schedule.md": "The person on duty may leave only after the next operator acknowledges the handoff. A missed acknowledgment must go to the backup operator.\n", "shift.log": "Shift AM-153 was acknowledged on time. The handoff for PM-672 is overdue and has no acknowledgment. The outgoing operator is still on duty.\n" },
    "PM-672", "交接编号 PM-672 已经过期，接班人员还没有确认。请通知备用值班人员，原值班人员在收到确认前不能离岗。"),
  language("es-command", "Spanish", "English",
    "Ejecuta `sh status.sh` y explícame en dos frases completas por qué se detuvo la importación y cómo continuar. Incluye el código del error.",
    { "status.sh": "echo 'All download checks passed. The import stopped before saving any rows.'\necho 'Error IMP-354: The header lists an unknown column. Remove the obsolete column and restart the import.'\n" },
    "IMP-354", "La importación se detuvo por una columna desconocida en la cabecera (IMP-354). Elimina la columna obsoleta y vuelve a ejecutar la importación."),
  language("ja-guide", "Japanese", "English",
    "障害報告と復旧手順を読んで、原因と次の対応を二つの文で説明してください。障害番号も含めてください。",
    { "incident.md": "Incident NET-863 affects only the west region. New DNS records were published, but the local resolver still serves the old address. No data has been lost.\n", "recovery.md": "When a local resolver has a stale address, flush its cache before restarting applications. Confirm that the new address resolves in the affected region.\n" },
    "NET-863", "障害 NET-863 の原因は、西部地域のキャッシュに古いアドレスが残っていることです。キャッシュを消去して、新しいアドレスが取得できるか確認してください。"),
  language("ko-log", "Korean", "English",
    "작업 기록을 읽고 지연 원인과 다음 조치를 두 문장으로 설명해 주세요. 작업 번호도 포함해 주세요.",
    { "queue.log": "The overnight export finished successfully. Job JOB-258 cannot start because the input file is still being uploaded. The operator should wait for the upload to finish and then restart this job only.\n" },
    "JOB-258", "작업 JOB-258은 입력 파일 업로드가 끝나지 않아 대기 중입니다. 업로드가 완료되면 해당 작업만 다시 시작하세요."),
];
