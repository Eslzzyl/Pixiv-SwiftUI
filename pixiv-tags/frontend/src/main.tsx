import { createRoot } from 'react-dom/client'
import { useCallback, useEffect, useRef, useState } from 'react'
import type { ChangeEvent, FormEvent, ReactNode } from 'react'
import './styles.css'

type Section = 'crawl' | 'search' | 'lookup' | 'translate' | 'library' | 'review' | 'import'
type JobKind = Section
type JobStatus = 'queued' | 'running' | 'stopping' | 'done' | 'failed' | 'cancelled'
type Progress = Record<string, number | string | boolean | null>
type Result = { name: string; official_translation?: string | null; last_seen_at?: string | null; count?: number; translation?: string | null; status?: string | null }
type Run = { id: string; kind: JobKind; params: Record<string, unknown>; status: JobStatus; progress: Progress; result: Result[]; message: string | null; created_at: string; finished_at: string | null }
type AppState = { summary: { total: number; zh_reviewed: number; en_reviewed: number }; capabilities: { pixiv: boolean; llm: boolean }; defaults: { crawl_depth: number }; operations: Partial<Record<JobKind, Run>>; catalog_version: number }
type Tag = { name: string; official_translation?: string | null; chinese_translation?: string | null; english_translation?: string | null; frequency?: number; chinese_reviewed?: boolean; english_reviewed?: boolean; zh_revision?: number; en_revision?: number; last_seen_at?: string | null; position?: number | null; total?: number; reviewed?: number; pending?: number; pending_count?: number; percent?: number }

class ApiError extends Error { status: number; constructor(message: string, status: number) { super(message); this.status = status } }
const api = async <T,>(path: string, init?: RequestInit): Promise<T> => {
  const headers = new Headers(init?.headers)
  if (!headers.has('Content-Type') && typeof init?.body === 'string') headers.set('Content-Type', 'application/json')
  const response = await fetch(`/api${path}`, { ...init, headers })
  if (!response.ok) {
    let message = `请求失败（${response.status}）`
    try { const body = await response.json(); if (typeof body.detail === 'string' && body.detail) message = body.detail } catch { /* non-json response */ }
    throw new ApiError(message, response.status)
  }
  return response.json() as Promise<T>
}

const icons: Record<string, string> = {
  crawl: 'M4 5h16M4 12h16M4 19h16', search: 'm21 21-4.4-4.4M10.5 18a7.5 7.5 0 1 1 0-15 7.5 7.5 0 0 1 0 15z', lookup: 'M5 5h14v14H5zM8 9h8M8 13h5', translate: 'M4 5h16M8 3v4m8-4v4M7 21l3-7 3 7m-5-2h4', library: 'M4 5.5A2.5 2.5 0 0 1 6.5 3H20v16H6.5A2.5 2.5 0 0 0 4 21.5zM4 5.5v16M8 7h8M8 11h8', review: 'M5 4h14a1 1 0 0 1 1 1v14l-4-2-4 2-4-2-4 2V5a1 1 0 0 1 1-1zM8 9h8M8 13h5', import: 'M12 15V3m0 0 5 5m-5-5L7 8M4 15v5h16v-5', download: 'M12 3v12m0 0 5-5m-5 5-5-5M4 21h16', upload: 'M12 15V3m0 0 5 5m-5-5L7 8M4 15v5h16v-5', close: 'm6 6 12 12M18 6 6 18', check: 'm5 12 4 4L19 6', stop: 'M6 6h12v12H6z', plus: 'M12 5v14M5 12h14', left: 'm15 18-6-6 6-6', right: 'm9 18 6-6-6-6', copy: 'M8 8h11v12H8zM5 16H4a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h11a1 1 0 0 1 1 1v1', tag: 'M3.5 5A1.5 1.5 0 0 1 5 3.5h5.6a2 2 0 0 1 1.4.6l8.4 8.4a1.5 1.5 0 0 1 0 2.1l-5.8 5.8a1.5 1.5 0 0 1-2.1 0l-8.4-8.4a2 2 0 0 1-.6-1.4zM7.5 7.5h.01',
}
function Icon({ name, size = 18 }: { name: string; size?: number }) { return <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d={icons[name] || icons.tag} /></svg> }
function Button({ children, variant = 'secondary', type = 'button', onClick, disabled }: { children: ReactNode; variant?: 'primary' | 'secondary' | 'danger' | 'ghost'; type?: 'button' | 'submit'; onClick?: () => void; disabled?: boolean }) { return <button className={`button button-${variant}`} type={type} onClick={onClick} disabled={disabled}>{children}</button> }
function Field({ label, children, hint }: { label: string; children: ReactNode; hint?: string }) { return <label className="field"><span>{label}</span>{children}{hint && <small>{hint}</small>}</label> }
function formatTime(value?: string | null) { if (!value) return '—'; const date = new Date(value); return Number.isNaN(date.getTime()) ? value : date.toLocaleString('zh-CN', { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' }) }
function statusLabel(value: JobStatus) { return ({ queued: '排队中', running: '运行中', stopping: '正在停止', done: '已完成', failed: '失败', cancelled: '已停止' })[value] }
function active(run?: Run) { return !!run && ['queued', 'running', 'stopping'].includes(run.status) }
const number = new Intl.NumberFormat('zh-CN')
const phaseLabels: Record<string, string> = { recommendation: '读取推荐作品', search: '正在搜索', rate_limit: 'Pixiv 限流，等待重试', translate: '正在生成译文' }
const translationLabels: Record<string, string> = { saved: '已保存', skipped: '已跳过', failed: '失败' }
const sampleMetrics = [['works', '不同作品'], ['tags', '不同标签'], ['new_tags', '新增入库'], ['existing_tags', '已有标签']]
const requestDetails = [['pages', '已读取页数'], ['duplicate_works', '重复作品'], ['observations', '新增作品与标签关联'], ['requests_per_minute', '过去一分钟读取页数']]
const runDetails: Partial<Record<JobKind, { metrics: string[][]; details?: string[][] }>> = {
  crawl: { metrics: sampleMetrics, details: [['pending', '待搜索标签'], ['searched', '已搜索标签'], ['max_depth_reached', '到达深度'], ...requestDetails] },
  search: { metrics: sampleMetrics, details: [...requestDetails, ['newest_at', '最新作品发布于'], ['oldest_at', '最早作品发布于']] },
  lookup: { metrics: [['hits', '命中标签'], ['translated', '含官方译名']] },
  translate: { metrics: [['processed', '已处理'], ['saved', '已保存译文'], ['skipped', '已跳过'], ['failed', '失败']], details: [['batch', '当前批次'], ['batches', '计划批次']] },
  import: { metrics: [['processed', '已处理译文'], ['imported', '已写入'], ['preserved', '保留原译文'], ['skipped', '已跳过']] },
}

function completionTitle(run: Run) {
  const names: Partial<Record<JobKind, string>> = { crawl: '抓取', search: '搜索', lookup: '联想查询', translate: '翻译', import: '导入' }
  return `${names[run.kind]}${run.status === 'failed' ? '失败' : run.status === 'cancelled' ? '已停止' : '完成'}`
}

function runSummary(run: Run) {
  const p = run.progress
  const n = (key: string) => typeof p[key] === 'number' ? number.format(p[key]) : '0'
  switch (run.kind) {
    case 'crawl': case 'search': return `读取 ${n('works')} 件作品，发现 ${n('tags')} 个标签：新增 ${n('new_tags')} 个，词库已有 ${n('existing_tags')} 个。`
    case 'lookup': return `命中 ${n('hits')} 个标签，其中 ${n('translated')} 个有官方译名。`
    case 'translate': return `处理 ${n('processed')} 个标签，保存 ${n('saved')} 条${run.params.language === 'en' ? '英文' : '中文'}译文，跳过 ${n('skipped')} 个，失败 ${n('failed')} 个。`
    case 'import': return `处理 ${n('processed')} 条译文，写入 ${n('imported')} 条，保留原译文 ${n('preserved')} 条，跳过 ${n('skipped')} 条。`
    default: return ''
  }
}

const nav: { key: Section; label: string; icon: string }[] = [
  { key: 'crawl', label: '推荐流抓取', icon: 'crawl' }, { key: 'search', label: '主题搜索', icon: 'search' },
  { key: 'lookup', label: 'Pixiv 标签联想', icon: 'lookup' },
  { key: 'translate', label: '批量翻译', icon: 'translate' }, { key: 'library', label: '标签库', icon: 'library' },
  { key: 'review', label: '人工审核', icon: 'review' }, { key: 'import', label: '导入与导出', icon: 'import' },
]

function RunState({ run, onStop }: { run?: Run; onStop: () => void }) {
  if (!run) return null
  const running = active(run)
  const p = run.progress
  const spec = runDetails[run.kind]
  const total = typeof p.total === 'number' ? p.total : 0
  const done = run.kind === 'crawl' || run.kind === 'search' ? p.pages : p.processed
  const phase = typeof p.phase === 'string' ? phaseLabels[p.phase] : undefined
  const metrics = spec?.metrics.filter(([key]) => p[key] != null) ?? []
  const details = spec?.details?.filter(([key]) => p[key] != null) ?? []
  return <section className="run-state" aria-label={running ? '实时进度' : '运行总结'}>
    <p className="run-params">运行参数：{Object.entries(run.params).map(([key, value]) => `${({ depth: '深度', max_requests: '最大请求数', query: '关键词', exact: '精确匹配', pages: '页数', language: '语言', limit: '处理上限' } as Record<string, string>)[key] ?? key}：${value == null ? '不限' : typeof value === 'boolean' ? value ? '是' : '否' : value === 'zh' ? '中文' : value === 'en' ? '英文' : String(value)}`).join(' · ') || '默认'}</p>
    <header className="run-heading">
      <div><h2>{running ? '实时进度' : completionTitle(run)}</h2><p className="run-meta">开始于 {formatTime(run.created_at)}{run.finished_at && ` · 结束于 ${formatTime(run.finished_at)}`}</p></div>
      <div className="run-actions">{running ? <><span className={`status-badge ${run.status}`}>{statusLabel(run.status)}</span><Button variant="danger" onClick={onStop} disabled={run.status === 'stopping'}><Icon name="stop" size={15} />停止</Button></> : <span className={`status-badge ${run.status}`}>{statusLabel(run.status)}</span>}</div>
    </header>
    {!running && (metrics.length > 0 || run.message) && <div className="run-outcome" role="status">
      {metrics.length > 0 && <p>{runSummary(run)}</p>}
      {run.status === 'failed' || run.status === 'cancelled' || run.kind === 'translate' && (p.total === 0 || Number(p.processed) > run.result.length) ? <p className={run.status === 'failed' ? 'error-text' : 'muted'}>{run.message}</p> : p.stop_reason && <p className="muted">结束原因：{p.stop_reason}</p>}
    </div>}
    {running && run.status === 'running' && <p className="run-message">{phase ?? (run.kind === 'import' ? '正在写入词库' : '正在准备')}{p.current_tag && <> · {run.kind === 'translate' ? '当前标签' : '查询'}：<b>{p.current_tag}</b></>}{run.kind === 'crawl' && typeof p.depth === 'number' && p.current_tag && ` · 深度 ${p.depth}`}{typeof p.wait_until === 'string' && ` · ${formatTime(p.wait_until)} 重试`}</p>}
    {running && total > 0 && typeof done === 'number' && <div className="run-progress"><progress aria-label="本次处理进度" value={done} max={total} /><span>{number.format(done)} / {number.format(total)}</span></div>}
    {metrics.length > 0 && <dl className="progress-grid">{metrics.map(([key, label]) => <div key={key}><dt>{label}</dt><dd>{number.format(Number(p[key]))}</dd></div>)}</dl>}
    {details.length > 0 && <dl className="run-details">{details.map(([key, label]) => <div key={key}><dt>{label}</dt><dd>{typeof p[key] === 'number' ? number.format(p[key]) : formatTime(String(p[key]))}</dd></div>)}</dl>}
  </section>
}
function ResultTable({ results, title, kind, run, openReview }: { results: Result[]; title: string; kind?: 'lookup' | 'translate'; run?: Run; openReview?: (name: string) => void }) {
  const [full, setFull] = useState<Result[] | null>(null)
  const [more, setMore] = useState(false)
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState('')
  const request = useRef(0)
  useEffect(() => { request.current++; setFull(null); setMore(false); setLoading(false); setError('') }, [run?.id])
  const loadResults = async (offset: number) => {
    if (!run || loading) return
    const id = ++request.current
    setLoading(true); setError('')
    try {
      const response = await api<{ items: Result[]; total: number; has_more: boolean }>(`/${run.kind}/results?job_id=${encodeURIComponent(run.id)}&offset=${offset}&limit=100`)
      if (id === request.current) { setFull(current => offset ? [...(current ?? []), ...response.items] : response.items); setMore(response.has_more) }
    } catch (e) { if (id === request.current) setError(e instanceof Error ? e.message : '结果加载失败') }
    finally { if (id === request.current) setLoading(false) }
  }
  const displayed = full ?? results
  return <section className="results"><div className="section-heading"><h3>{title}</h3><span>显示 {number.format(displayed.length)} 项{typeof run?.progress.result_total === 'number' && ` / 共 ${number.format(run.progress.result_total)} 项`}{!full && run?.progress.result_truncated ? '（预览已截取）' : ''}</span></div>{displayed.length ? <div className="table-wrap"><table>
    <thead><tr><th>标签</th><th>官方译名</th>{kind === 'translate' ? <><th>生成译文</th><th>处理结果</th></> : kind !== 'lookup' && <><th>最近出现</th><th>作品数</th></>}</tr></thead>
    <tbody>{displayed.map(item => <tr key={item.name}><td>{openReview ? <button className="tag-link" onClick={() => openReview(item.name)}>{item.name}</button> : item.name}</td><td>{item.official_translation || '—'}</td>{kind === 'translate' ? <><td>{item.translation || '—'}</td><td>{translationLabels[item.status ?? ''] ?? '—'}</td></> : kind !== 'lookup' && <><td>{formatTime(item.last_seen_at)}</td><td>{item.count ?? '—'}</td></>}</tr>)}</tbody>
  </table></div> : <Empty title="暂无结果" detail="本次查询或处理产生的条目会显示在这里。" />}{error && <p className="error-text" role="alert">{error}</p>}{run && ['crawl', 'search', 'translate'].includes(run.kind) && (full ? more : !!run.progress.result_truncated) && <Button disabled={loading} onClick={() => void loadResults(full?.length ?? 0)}>{loading ? '加载中…' : full ? '加载更多' : '查看完整结果'}</Button>}</section>
}
function Empty({ title, detail }: { title: string; detail: string }) { return <div className="empty"><strong>{title}</strong><span>{detail}</span></div> }
function Page({ title, detail, children, run, onStop, childrenBelow }: { title: string; detail: string; children: ReactNode; run?: Run; onStop: () => void; childrenBelow?: ReactNode }) {
  return <div className="content"><div className="page-intro"><h1>{title}</h1><p>{detail}</p></div>
    <RunState run={run} onStop={onStop} />
    <section className="form-panel" aria-label="运行设置">{children}</section>
    {childrenBelow}
  </div>
}
function toOptionalNumber(input: string, nullable = false) { const trimmed = input.trim(); return trimmed ? Number(trimmed) : nullable ? null : undefined }

function Crawl({ state, run, start, stop, openResult }: OperationProps) {
  const [depth, setDepth] = useState(''); const [maxRequests, setMaxRequests] = useState('')
  useEffect(() => { if (depth === '' && state) setDepth(String(state.defaults.crawl_depth)) }, [state, depth])
  const submit = (event: FormEvent) => { event.preventDefault(); start('crawl', { depth: Number(depth || state?.defaults.crawl_depth || 0), max_requests: toOptionalNumber(maxRequests, true) }) }
  return <Page title="推荐流抓取" detail="从 Pixiv 推荐作品出发，沿新发现的标签继续搜索。" run={run} onStop={() => stop('crawl')} childrenBelow={run && <ResultTable results={run.result} title="本次发现的标签" run={run} openReview={openResult} />}><form onSubmit={submit}><div className="form-grid"><Field label="抓取深度" hint="深度为 0 时，搜索推荐作品里的新标签。"><input type="number" min="0" value={depth} onChange={e => setDepth(e.target.value)} required /></Field><Field label="最大请求数" hint="留空时搜完整个队列"><input type="number" min="1" value={maxRequests} onChange={e => setMaxRequests(e.target.value)} /></Field></div><div className="form-actions"><Button variant="primary" type="submit" disabled={!state?.capabilities.pixiv || active(run)}>开始抓取</Button>{state && !state.capabilities.pixiv && <span className="muted">Pixiv API 未配置</span>}</div></form></Page>
}
function Search({ state, run, start, stop, openResult }: OperationProps) { const [query, setQuery] = useState(''); const [exact, setExact] = useState(false); const [pages, setPages] = useState(''); const submit = (e: FormEvent) => { e.preventDefault(); if (!query.trim()) return; const params: Record<string, unknown> = { query: query.trim(), exact }; const page = toOptionalNumber(pages); if (page !== undefined) params.pages = page; start('search', params) }; return <Page title="主题搜索" detail="从最新发布的作品开始搜索，按标签整理结果。" run={run} onStop={() => stop('search')} childrenBelow={run?.result && <ResultTable results={run.result} title="最新标签" run={run} openReview={openResult} />}><form onSubmit={submit}><Field label="主题关键词"><input value={query} maxLength={500} onChange={e => setQuery(e.target.value)} placeholder="例如：猫耳" required /></Field><div className="form-grid"><Field label="页数" hint="留空时继续搜索至末页"><input type="number" min="1" value={pages} onChange={e => setPages(e.target.value)} /></Field><label className="check-field"><input type="checkbox" checked={exact} onChange={e => setExact(e.target.checked)} />精确匹配</label></div><div className="form-actions"><Button variant="primary" type="submit" disabled={!state?.capabilities.pixiv || active(run)}>开始搜索</Button>{state && !state.capabilities.pixiv && <span className="muted">Pixiv API 未配置</span>}</div></form></Page> }
function Lookup({ state, run, start, stop, openResult }: OperationProps) { const [query, setQuery] = useState(''); const submit = (e: FormEvent) => { e.preventDefault(); if (query.trim()) start('lookup', { query: query.trim() }) }; return <Page title="Pixiv 标签联想" detail="输入 Pixiv 标签关键词，查看相关命中和已有翻译。" run={run} onStop={() => stop('lookup')} childrenBelow={run?.result && <ResultTable results={run.result} title="联想结果" kind="lookup" run={run} openReview={openResult} />}><form onSubmit={submit}><Field label="关键词"><input value={query} maxLength={500} onChange={e => setQuery(e.target.value)} placeholder="例如：制服" required /></Field><div className="form-actions"><Button variant="primary" type="submit" disabled={!state?.capabilities.pixiv || active(run)}>开始联想</Button></div></form></Page> }
function Translate({ state, run, start, stop, openResult }: OperationProps) { const [language, setLanguage] = useState<'zh' | 'en'>('zh'); const [limit, setLimit] = useState(''); const submit = (e: FormEvent) => { e.preventDefault(); start('translate', { language, limit: toOptionalNumber(limit, true) }) }; return <Page title="批量翻译" detail="生成中文或英文建议译文，供人工审核。" run={run} onStop={() => stop('translate')} childrenBelow={run?.result && <ResultTable results={run.result} title="最近处理的标签" kind="translate" run={run} openReview={openResult} />}><form onSubmit={submit}><div className="form-grid"><Field label="目标语言"><select value={language} onChange={e => setLanguage(e.target.value as 'zh' | 'en')}><option value="zh">中文</option><option value="en">英文</option></select></Field><Field label="处理上限" hint="留空时处理所选语言的全部待翻译标签"><input type="number" min="1" value={limit} onChange={e => setLimit(e.target.value)} /></Field></div><div className="form-actions"><Button variant="primary" type="submit" disabled={!state?.capabilities.llm || active(run)}>开始翻译</Button>{state && !state.capabilities.llm && <span className="muted">LLM API 未配置</span>}</div></form></Page> }

type OperationProps = { state: AppState | null; run?: Run; start: (kind: JobKind, params: Record<string, unknown>) => Promise<void>; stop: (kind: JobKind) => Promise<void>; notice?: (type: 'ok' | 'error', text: string) => void; openResult?: (name: string) => void }

function Library({ catalogVersion, openReview, notice }: { catalogVersion: number; openReview: (tag: Tag) => void; notice: (type: 'ok' | 'error', text: string) => void }) { const [query, setQuery] = useState(''); const [input, setInput] = useState(''); const [items, setItems] = useState<Tag[]>([]); const [offset, setOffset] = useState(0); const [hasMore, setHasMore] = useState(false); const [loading, setLoading] = useState(true); const [selected, setSelected] = useState<Tag | null>(null); const request = useRef(0); const load = useCallback(async (q: string, nextOffset: number) => { const id = ++request.current; setLoading(true); try { const response = await api<{ items: Tag[]; has_more: boolean }>(`/tags?q=${encodeURIComponent(q)}&offset=${nextOffset}&limit=40`); if (id !== request.current) return; setItems(current => nextOffset ? [...current, ...response.items] : response.items); setHasMore(response.has_more); setOffset(nextOffset) } catch (error) { if (id === request.current) notice('error', error instanceof Error ? error.message : '标签库加载失败') } finally { if (id === request.current) setLoading(false) } }, [notice]); useEffect(() => { void load(query, 0) }, [catalogVersion]) // refresh after a catalog change
  const drawer = useRef<HTMLElement>(null)
  useEffect(() => {
    if (!selected) return
    const previous = document.activeElement as HTMLElement | null
    const element = drawer.current
    element?.querySelector<HTMLButtonElement>('button')?.focus()
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') { event.preventDefault(); setSelected(null); return }
      if (event.key !== 'Tab' || !element) return
      const controls = Array.from(element.querySelectorAll<HTMLElement>('button:not(:disabled), a[href], input:not(:disabled), select:not(:disabled), textarea:not(:disabled), [tabindex]:not([tabindex="-1"])'))
      if (!controls.length) { event.preventDefault(); return }
      const first = controls[0], last = controls[controls.length - 1]
      if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last.focus() }
      else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first.focus() }
    }
    document.addEventListener('keydown', onKeyDown)
    return () => { document.removeEventListener('keydown', onKeyDown); previous?.focus() }
  }, [selected])
  const search = (e: FormEvent) => { e.preventDefault(); const next = input.trim(); setQuery(next); void load(next, 0) }; return <div className="content"><div className="page-intro"><h1>标签库</h1><p>按原文或译文搜索，选中标签可查看详情。</p></div><section className="panel library-panel"><form className="library-search" onSubmit={search}><input aria-label="搜索标签或译文" value={input} onChange={e => setInput(e.target.value)} placeholder="搜索标签或翻译" /><Button type="submit" variant="secondary">搜索</Button></form>{loading ? <div className="loading">加载中…</div> : items.length ? <div className="table-wrap"><table><thead><tr><th>标签</th><th>中文</th><th>英文</th><th>出现次数</th><th>最近出现</th></tr></thead><tbody>{items.map(item => <tr key={item.name}><td><button className="tag-link" onClick={() => setSelected(item)}>{item.name}</button></td><td>{item.chinese_translation || '—'}</td><td>{item.english_translation || '—'}</td><td>{item.frequency ?? '—'}</td><td>{formatTime(item.last_seen_at)}</td></tr>)}</tbody></table></div> : <Empty title="暂无标签" detail="换一个关键词试试。" />}{hasMore && <div className="load-more"><Button disabled={loading} onClick={() => void load(query, offset + 40)}>加载更多</Button></div>}</section>{selected && <div className="drawer-backdrop" onClick={() => setSelected(null)}><aside ref={drawer} className="drawer" role="dialog" aria-modal="true" aria-label={`标签详情：${selected.name}`} onClick={e => e.stopPropagation()}><button className="icon-button" onClick={() => setSelected(null)} aria-label="关闭"><Icon name="close" /></button><h3>{selected.name}</h3><p>官方翻译：{selected.official_translation || '—'}</p><p>中文：{selected.chinese_translation || '—'} · {selected.chinese_reviewed ? '已审核' : '待审核'}</p><p>英文：{selected.english_translation || '—'} · {selected.english_reviewed ? '已审核' : '待审核'}</p><Button variant="primary" onClick={() => { setSelected(null); openReview(selected) }}>进入人工审核</Button></aside></div>}</div> }

function Review({ catalogVersion, initialTag, summary, notice, onDirty }: { catalogVersion: number; initialTag: Tag | null; summary: AppState['summary'] | undefined; notice: (type: 'ok' | 'error', text: string) => void; onDirty: (dirty: boolean) => void }) {
  const [language, setLanguage] = useState<'zh' | 'en'>('zh')
  const [pending, setPending] = useState(true)
  const [tag, setTag] = useState<Tag | null>(initialTag)
  const [draft, setDraft] = useState('')
  const [dirty, setDirty] = useState(false)
  const [loading, setLoading] = useState(false)
  const [saving, setSaving] = useState(false)
  const savingRef = useRef(false)
  const [conflict, setConflict] = useState<Tag | null>(null)
  const [error, setError] = useState('')
  const [query, setQuery] = useState('')
  const [results, setResults] = useState<Tag[]>([])
  const [searchIndex, setSearchIndex] = useState(0)
  const [searchLoading, setSearchLoading] = useState(false)
  const [searchError, setSearchError] = useState('')
  const [searchMore, setSearchMore] = useState(false)
  const request = useRef(0)
  const searchRequest = useRef(0)
  const lastTarget = useRef<Tag | null>(null)
  const textarea = useRef<HTMLTextAreaElement>(null)
  const focusAfterSave = useRef(false)
  const scope = useRef<{ language: string; pending: boolean; catalogVersion: number } | null>(null)

  const translationFor = useCallback((item: Tag) => language === 'zh' ? item.chinese_translation || '' : item.english_translation || '', [language])
  const clearDirty = useCallback(() => { setDirty(false); onDirty(false) }, [onDirty])
  const markDraft = (value: string, focus = false) => { setDraft(value); setDirty(true); onDirty(true); if (focus) window.setTimeout(() => textarea.current?.focus(), 0) }
  const guard = useCallback(() => {
    if (savingRef.current) return false
    if (!dirty) return true
    if (!window.confirm('当前审核草稿还没有保存，确定要放弃吗？')) return false
    return true
  }, [dirty])

  const showTag = useCallback((next: Tag, reset = true) => {
    setTag(next)
    setDraft(translationFor(next))
    setError('')
    setConflict(null)
    if (reset) clearDirty()
  }, [clearDirty, translationFor])

  const load = useCallback(async (direction: 'next' | 'prev', nextPending: boolean, skipWestern = false, force = false, from?: string) => {
    if (dirty && !force) return
    const id = ++request.current
    setLoading(true)
    setError('')
    try {
      const params = new URLSearchParams({ language, direction, pending: String(nextPending), skip_western: String(skipWestern) })
      if (from !== undefined ? from : tag?.name) params.set('current', from ?? tag!.name)
      const next = await api<Tag | null>(`/review?${params}`)
      if (id !== request.current) return
      if (!next) {
        setError(direction === 'prev' ? '当前已经到达队列开头' : '当前已经到达队列末尾')
        return
      }
      showTag(next)
    } catch (e) {
      if (id === request.current) setError(e instanceof Error ? e.message : '审核条目加载失败')
    } finally {
      if (id === request.current) setLoading(false)
    }
  }, [dirty, language, showTag, tag?.name])

  const firstPending = useCallback(() => {
    if (guard()) void load('next', true, false, true, '')
  }, [guard, load])

  const navigate = (direction: 'next' | 'prev', nextPending: boolean, skipWestern = false) => {
    if (guard()) void load(direction, nextPending, skipWestern, true)
  }

  const save = async (move: boolean, reviewed = true) => {
    if (!tag || savingRef.current || conflict) return
    savingRef.current = true
    setSaving(true)
    try {
      const revision = language === 'zh' ? tag.zh_revision ?? 0 : tag.en_revision ?? 0
      const saved = await api<Tag>('/review', { method: 'PUT', body: JSON.stringify({
        name: tag.name, language, translation: draft, reviewed, revision,
      }) })
      showTag(saved)
      setResults(current => current.map(item => item.name === saved.name ? { ...item, ...saved } : item))
      notice('ok', reviewed ? '审核已保存' : '草稿已保存')
      if (move) { focusAfterSave.current = true; await load('next', true, false, true) }
    } catch (e) {
      if (e instanceof ApiError && e.status === 409) {
        setError('条目已更新，请比较最新译文后选择处理方式。')
        try { setConflict(await api<Tag>(`/tag?name=${encodeURIComponent(tag.name)}&language=${language}`)) }
        catch (readError) { setError(readError instanceof Error ? readError.message : '读取最新条目失败，草稿已保留') }
      } else setError(e instanceof Error ? e.message : '保存失败，草稿已保留')
    } finally { savingRef.current = false; setSaving(false) }
  }

  const saveDraft = () => save(false, false)

  useEffect(() => {
    if (!loading && !saving && focusAfterSave.current) {
      focusAfterSave.current = false
      textarea.current?.focus()
    }
  }, [loading, saving])

  useEffect(() => {
    if (!dirty) return
    const beforeUnload = (event: BeforeUnloadEvent) => { event.preventDefault(); event.returnValue = '' }
    window.addEventListener('beforeunload', beforeUnload)
    return () => window.removeEventListener('beforeunload', beforeUnload)
  }, [dirty])

  useEffect(() => {
    const previous = scope.current
    scope.current = { language, pending, catalogVersion }
    if (initialTag && initialTag !== lastTarget.current) {
      lastTarget.current = initialTag
      request.current++
      showTag(initialTag)
      return
    }
    const changed = !previous || previous.language !== language || previous.pending !== pending
    if (!dirty && (changed || !tag && previous?.catalogVersion !== catalogVersion)) {
      void load('next', pending, false, true, '')
    }
  }, [catalogVersion, dirty, initialTag, language, load, pending, showTag, tag])

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      const target = event.target as HTMLElement
      const editing = target.matches('input, textarea, select, button, [contenteditable]:not([contenteditable="false"])')
      if ((event.metaKey || event.ctrlKey) && event.key === 'Enter' && (!editing || target.matches('textarea'))) {
        event.preventDefault()
        if (!loading && !saving) void save(true)
      } else if (!editing && event.key === 'ArrowLeft') {
        event.preventDefault()
        navigate('prev', event.altKey)
      } else if (!editing && event.key === 'ArrowRight') {
        event.preventDefault()
        if (event.altKey && event.shiftKey) navigate('next', true, true)
        else navigate('next', event.altKey)
      }
    }
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  })

  useEffect(() => {
    const value = query.trim()
    const id = ++searchRequest.current
    setResults([]); setSearchIndex(0); setSearchMore(false); setSearchError('')
    if (!value) { setSearchLoading(false); return }
    setSearchLoading(true)
    const timer = window.setTimeout(async () => {
      try {
        const response = await api<{ items: Tag[]; has_more: boolean }>(`/tags?q=${encodeURIComponent(value)}&limit=20`)
        if (id === searchRequest.current) { setResults(response.items); setSearchMore(response.has_more) }
      } catch (e) { if (id === searchRequest.current) setSearchError(e instanceof Error ? e.message : '搜索失败') }
      finally { if (id === searchRequest.current) setSearchLoading(false) }
    }, 300)
    return () => window.clearTimeout(timer)
  }, [query])

  const moreResults = async () => {
    const id = searchRequest.current
    setSearchLoading(true); setSearchError('')
    try {
      const response = await api<{ items: Tag[]; has_more: boolean }>(`/tags?q=${encodeURIComponent(query.trim())}&offset=${results.length}&limit=20`)
      if (id === searchRequest.current) { setResults(current => [...current, ...response.items]); setSearchMore(response.has_more) }
    } catch (e) { if (id === searchRequest.current) setSearchError(e instanceof Error ? e.message : '搜索失败') }
    finally { if (id === searchRequest.current) setSearchLoading(false) }
  }

  const jump = async (name: string) => {
    if (!guard()) return
    const id = ++request.current
    setLoading(true)
    try {
      const next = await api<Tag>(`/tag?name=${encodeURIComponent(name)}&language=${language}`)
      if (id !== request.current) return
      showTag(next)
    } catch (e) { if (id === request.current) setError(e instanceof Error ? e.message : '跳转失败') }
    finally { if (id === request.current) setLoading(false) }
  }

  const addTag = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault()
    const formElement = event.currentTarget
    const form = new FormData(formElement)
    const name = String(form.get('name') || '').trim()
    const translation = String(form.get('translation') || '').trim()
    if (!name || !translation || !guard()) return
    try {
      const created = await api<Tag>('/tags', { method: 'POST', body: JSON.stringify({ name, translation, language }) })
      formElement.reset()
      const withPosition = await api<Tag>(`/tag?name=${encodeURIComponent(name)}&language=${language}`)
      showTag(withPosition ?? created)
      notice('ok', '标签已添加')
    } catch (e) { notice('error', e instanceof Error ? e.message : '添加失败') }
  }

  const total = tag?.total ?? summary?.total ?? 0
  const reviewed = tag?.reviewed ?? (language === 'zh' ? summary?.zh_reviewed : summary?.en_reviewed) ?? 0
  const pendingCount = tag?.pending ?? tag?.pending_count ?? Math.max(0, total - reviewed)
  const percent = tag?.percent ?? (total ? reviewed * 100 / total : 0)
  const position = tag?.position ?? null
  return <div className="content">
    <div className="page-intro"><h1>人工审核</h1></div>
    <div className="review-layout">
      <aside className="review-search" aria-label="搜索标签">
        <input aria-label="搜索标签或译文" role="combobox" aria-autocomplete="list" aria-expanded={results.length > 0} aria-controls="review-search-list" aria-activedescendant={results[searchIndex] ? `review-search-${searchIndex}` : undefined} value={query} onChange={e => setQuery(e.target.value)} onKeyDown={e => {
          if (e.nativeEvent.isComposing) return
          if (e.key === 'ArrowDown' && results.length) { e.preventDefault(); setSearchIndex(index => Math.min(index + 1, results.length - 1)) }
          else if (e.key === 'ArrowUp' && results.length) { e.preventDefault(); setSearchIndex(index => Math.max(index - 1, 0)) }
          else if (e.key === 'Enter' && results[searchIndex]) { e.preventDefault(); void jump(results[searchIndex].name) }
          else if (e.key === 'Escape') { setQuery(''); setResults([]) }
        }} placeholder="搜索标签或译文" autoComplete="off" />
        {(results.length > 0 || searchLoading || !!searchError || !!query.trim()) && <div className="review-search-results" id="review-search-list" role="listbox">
          {results.map((item, index) => <button id={`review-search-${index}`} role="option" aria-selected={index === searchIndex} key={item.name} type="button" onMouseEnter={() => setSearchIndex(index)} onClick={() => void jump(item.name)}>
            <span><b>{item.name}</b><small>官方：{item.official_translation || '无'} · {language === 'zh' ? item.chinese_translation || '无' : item.english_translation || '无'}</small></span>
            <em>{language === 'zh' ? item.chinese_reviewed ? '已审核' : '待审核' : item.english_reviewed ? '已审核' : '待审核'}</em>
          </button>)}
          {searchLoading && <p role="status" className="muted">搜索中…</p>}
          {searchError && <p role="alert" className="error-text">{searchError}</p>}
          {query.trim() && !searchLoading && !searchError && !results.length && <p className="muted">未找到匹配的标签</p>}
          {searchMore && <Button disabled={searchLoading} onClick={() => void moreResults()}>加载更多</Button>}
        </div>}
      </aside>
      <div className="review-main">
    <section className="review-controls">
      <select aria-label="审核语言" value={language} onChange={e => { if (guard()) { clearDirty(); setLanguage(e.target.value as 'zh' | 'en') } }}>
        <option value="zh">中文审核</option><option value="en">英文审核</option>
      </select>
      <label className="toggle-label"><input type="checkbox" checked={pending} onChange={e => { if (guard()) { clearDirty(); setPending(e.target.checked) } }} />仅看待审核</label>
      <details className="review-add"><summary>手动添加</summary><form onSubmit={addTag}><input name="name" placeholder="原文" aria-label="新标签原文" required /><input name="translation" placeholder="译文" aria-label="新标签译文" required /><Button type="submit" variant="secondary">添加</Button></form></details>
      <span className="review-position">{position ? `${number.format(position)} / ${number.format(total)}` : `— / ${number.format(total)}`} · 待审核 {number.format(pendingCount)} · {percent.toFixed(1)}%</span>
    </section>
    <section className="review-editor">
      {loading ? <div className="loading">加载中…</div> : tag ? <>
        <div className="review-title"><div><span className="eyebrow">Pixiv 标签 · {tag.frequency ?? 0} 次出现</span><h3>{tag.name}</h3><span className={language === 'zh' ? tag.chinese_reviewed ? 'review-badge reviewed' : 'review-badge pending' : tag.english_reviewed ? 'review-badge reviewed' : 'review-badge pending'}>{language === 'zh' ? tag.chinese_reviewed ? '已审核' : '待审核' : tag.english_reviewed ? '已审核' : '待审核'}</span></div><span>官方译文：{tag.official_translation || '无'}</span></div>
        <Field label={language === 'zh' ? '中文译文' : '英文译文'}><textarea ref={textarea} value={draft} disabled={saving} onChange={e => markDraft(e.target.value)} /></Field>
        <div className="review-actions quick-actions">          <div><Button disabled={saving} onClick={() => markDraft(tag.name, true)}>复制原文</Button><Button disabled={saving || !tag.official_translation} onClick={() => tag.official_translation && markDraft(tag.official_translation, true)}>复制官方译文</Button><Button disabled={!tag.name} onClick={() => window.open(`https://www.pixiv.net/tags/${encodeURIComponent(tag.name)}/artworks`, '_blank', 'noopener,noreferrer')}>搜索 Pixiv</Button></div></div>
        {error && <p className="error-text" role="alert">{error}</p>}
        {conflict && <div className="review-conflict"><p>最新译文：{translationFor(conflict) || '（空）'}</p><p>当前草稿：{draft || '（空）'}</p><Button onClick={() => showTag(conflict)}>使用最新译文</Button><Button onClick={() => { setTag(conflict); setConflict(null); setError(''); setDirty(true); onDirty(true) }}>保留草稿并重新保存</Button></div>}
        <div className="review-actions review-actionbar">
          <div><Button disabled={saving} onClick={() => navigate('prev', pending)}>上一个</Button><Button disabled={saving} onClick={() => navigate('next', pending)}>下一个</Button>
            <details className="review-more"><summary>更多导航</summary><div>
              <Button onClick={() => navigate('prev', false)}>所有标签上一个</Button><Button onClick={() => navigate('next', false)}>所有标签下一个</Button>
              <Button onClick={firstPending}>第一个未审核</Button><Button onClick={() => navigate('prev', true)}>未审核上一个</Button><Button onClick={() => navigate('next', true)}>未审核下一个</Button><Button onClick={() => navigate('next', true, true)}>未审核下一个（跳过欧美）</Button>
            </div></details>
          </div>
          <div><span className={dirty ? 'draft-dirty' : 'draft-clean'}>{dirty ? '草稿未保存' : '已保存'}</span><Button disabled={saving || !!conflict} onClick={() => void saveDraft()}>保存草稿</Button><Button disabled={saving || !!conflict} variant="primary" onClick={() => void save(true)}>保存并下一个</Button></div>
        </div>
      </> : <Empty title={error ? '载入失败' : '暂无审核条目'} detail={error || '当前筛选范围没有待审核标签。'} />}
    </section>
      </div>
    </div>
  </div>
}

function ImportExport({ run, stop, notice }: { run?: Run; stop: OperationProps['stop']; notice: NonNullable<OperationProps['notice']> }) {
  const [fileName, setFileName] = useState('')
  const [uploading, setUploading] = useState(false)
  const importFile = async (event: ChangeEvent<HTMLInputElement>) => {
    const file = event.currentTarget.files?.[0]
    event.currentTarget.value = ''
    if (!file || !window.confirm(`确认导入“${file.name}”？已审核译文将保留。`)) return
    setUploading(true)
    try {
      await api<Run>('/import', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: file })
      setFileName(file.name)
    } catch (error) {
      notice('error', error instanceof Error ? error.message : '词库导入失败')
    } finally { setUploading(false) }
  }
  return <div className="content">
    <div className="page-intro"><h1>导入与导出</h1><p>导入 JSON 词库，或下载当前已审核的译文。</p></div>
    <RunState run={run} onStop={() => stop('import')} />
    <section className="form-panel transfer-panel" aria-label="词库文件">
      <label className="file-picker button button-primary"><input aria-label="选择 JSON 词库" type="file" accept="application/json,.json" onChange={importFile} disabled={uploading || active(run)} /><Icon name="upload" size={16} />选择 JSON 词库</label>
      <p className="muted">{uploading ? '正在上传…' : fileName ? `最近选择：${fileName}` : '导入会保留已审核的译文。'}</p>
      <a className="button button-secondary export-link" href="/api/export"><Icon name="download" size={16} />下载已审核译文</a>
    </section>
  </div>
}

function App() {
  const [section, setSection] = useState<Section>('crawl')
  const currentSection = useRef<Section>('crawl')
  const [state, setState] = useState<AppState | null>(null)
  const [online, setOnline] = useState(false)
  const [notice, setNotice] = useState<{ type: 'ok' | 'error'; text: string } | null>(null)
  const [completions, setCompletions] = useState<Run[]>([])
  const [reviewTarget, setReviewTarget] = useState<Tag | null>(null)
  const [reviewDirty, setReviewDirty] = useState(false)
  const noticeTimer = useRef<number | undefined>(undefined)
  const showNotice = useCallback((type: 'ok' | 'error', text: string) => {
    window.clearTimeout(noticeTimer.current)
    setNotice({ type, text })
    noticeTimer.current = window.setTimeout(() => setNotice(null), 4200)
  }, [])
  useEffect(() => {
    let previous: AppState['operations'] | undefined
    const events = new EventSource('/api/events')
    events.onmessage = event => {
      const snapshot = JSON.parse(event.data) as AppState
      const last = previous
      previous = snapshot.operations
      if (last) {
        const finished = Object.values(snapshot.operations).filter(run => {
          const prior = last[run.kind]
          return run.kind !== currentSection.current && run.finished_at && (prior?.id !== run.id || !prior.finished_at)
        })
        if (finished.length) setCompletions(current => [...current.filter(run => !finished.some(next => next.kind === run.kind)), ...finished])
      }
      setState(snapshot)
      setOnline(true)
    }
    events.onerror = () => setOnline(false)
    return () => { events.close(); window.clearTimeout(noticeTimer.current) }
  }, [])
  const requestSection = (next: Section) => {
    if (next === section) return true
    if (section === 'review' && reviewDirty && !window.confirm('当前审核草稿还没有保存，确定要离开吗？')) return false
    if (section === 'review') { setReviewDirty(false); setReviewTarget(null) }
    currentSection.current = next
    setSection(next)
    setCompletions(current => current.filter(item => item.kind !== next))
    window.scrollTo(0, 0)
    return true
  }
  const start: OperationProps['start'] = async (kind, params) => {
    try { await api<Run>(`/${kind}/start`, { method: 'POST', body: JSON.stringify(params) }) }
    catch (error) { showNotice('error', error instanceof Error ? error.message : '启动失败') }
  }
  const stop: OperationProps['stop'] = async kind => {
    const run = state?.operations[kind]
    if (!run) return
    try { await api(`/${kind}/stop`, { method: 'POST', body: JSON.stringify({ id: run.id }) }) }
    catch (error) { showNotice('error', error instanceof Error ? error.message : '停止失败') }
  }
  const openReview = (tag: Tag) => { if (requestSection('review')) setReviewTarget(tag) }
  const run = (kind: JobKind) => state?.operations[kind]
  const openResult = async (name: string) => {
    try { openReview(await api<Tag>(`/tag?name=${encodeURIComponent(name)}&language=zh`)) }
    catch (error) { showNotice('error', error instanceof ApiError && error.status === 404 ? '该标签尚未入库，无法审核' : error instanceof Error ? error.message : '读取标签失败') }
  }
  const props = { state, start, stop, openResult }
  const catalogVersion = state?.catalog_version ?? 0
  const pages: Record<Section, ReactNode> = {
    crawl: <Crawl {...props} run={run('crawl')} />,
    search: <Search {...props} run={run('search')} />,
    lookup: <Lookup {...props} run={run('lookup')} />,
    translate: <Translate {...props} run={run('translate')} />,
    library: <Library catalogVersion={catalogVersion} openReview={openReview} notice={showNotice} />,
    review: <Review catalogVersion={catalogVersion} initialTag={reviewTarget} summary={state?.summary} notice={showNotice} onDirty={setReviewDirty} />,
    import: <ImportExport run={run('import')} stop={stop} notice={showNotice} />,
  }
  const dismiss = (id: string) => setCompletions(current => current.filter(item => item.id !== id))
  return <div className="app-shell">
    <aside className="sidebar">
      <div className="brand"><Icon name="tag" size={22} /><strong>Pixiv Tags</strong></div>
      <nav className="nav-grid" aria-label="功能导航">{nav.map(item => {
        const itemRun = run(item.key)
        return <button key={item.key} className={`nav-item ${section === item.key ? 'active' : ''}`} aria-current={section === item.key ? 'page' : undefined} onClick={() => requestSection(item.key)}><Icon name={item.icon} /><span>{item.label}</span>{itemRun && active(itemRun) && <span className={`nav-run ${itemRun.status}`}>{statusLabel(itemRun.status)}</span>}</button>
      })}</nav>
      <div className="sidebar-foot"><span className={`connection-dot ${online ? 'online' : ''}`}></span>{online ? '实时同步' : state ? '正在重新连接' : '等待连接'}</div>
    </aside>
    <main className="main"><div className="page-stack">{nav.map(item => <div key={item.key} hidden={section !== item.key}>{pages[item.key]}</div>)}</div></main>
    <div className="notifications" aria-live="polite" aria-relevant="additions text">
      {notice && <div className={`notice notice-${notice.type}`}>{notice.text}</div>}
      {completions.map(item => <div key={item.id} className="notice completion"><div><strong>{completionTitle(item)}</strong><p>{item.status === 'failed' || !Object.keys(item.progress).length ? item.message : runSummary(item)}</p><button className="tag-link" onClick={() => requestSection(item.kind)}>查看总结</button></div><button className="icon-button" aria-label={`关闭${completionTitle(item)}通知`} onClick={() => dismiss(item.id)}><Icon name="close" size={16} /></button></div>)}
    </div>
  </div>
}

createRoot(document.getElementById('root')!).render(<App />)
