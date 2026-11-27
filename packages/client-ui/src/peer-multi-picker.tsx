import { useEffect, useId, useMemo, useRef, useState } from "react";
import { t } from "./i18n.ts";
import { filterPeerCandidates, resolvePeerLabel, type PeerCandidate, type PeerMode } from "./peer-search.ts";

export function PeerMultiPicker({
  label, mode, value, onChange, catalog, onRemoteSearch, placeholder, allowCustomId = true, disabled = false,
}: {
  label: string;
  mode: PeerMode;
  value: string[];
  onChange: (next: string[]) => void;
  catalog: readonly PeerCandidate[];
  onRemoteSearch?: (query: string) => Promise<void> | void;
  placeholder?: string;
  allowCustomId?: boolean;
  disabled?: boolean;
}) {
  const id = useId();
  const root = useRef<HTMLDivElement>(null);
  const input = useRef<HTMLInputElement>(null);
  const [query, setQuery] = useState("");
  const [limit, setLimit] = useState(60);
  const [open, setOpen] = useState(false);
  const [searching, setSearching] = useState(false);
  const [searchFailed, setSearchFailed] = useState(false);
  const trimmed = query.trim();
  const visible = open && !disabled;
  const peers = useMemo(() => visible ? filterPeerCandidates(catalog, mode, trimmed) : [], [catalog, mode, visible, trimmed]);
  const known = trimmed && catalog.some((peer) => peer.id === trimmed);
  const canAdd = allowCustomId && !!trimmed && !/\s|[,，;；|]/.test(trimmed)
    && !value.includes(trimmed) && !known
    && (mode === "all" || (mode === "groups" ? trimmed.endsWith("@chatroom")
      : trimmed !== "filehelper" && !trimmed.endsWith("@chatroom")));

  useEffect(() => {
    if (!visible) return;
    function outside(event: MouseEvent | FocusEvent) {
      if (!(event.target instanceof Node) || root.current?.contains(event.target)) return;
      const dialog = root.current?.closest('[role="dialog"],dialog');
      if (event.type === "click" && dialog?.parentElement === event.target &&
          dialog.parentElement.classList.contains("overlay-backdrop")) {
        // A first click on the backdrop dismisses the picker, not its host dialog.
        event.preventDefault();
        event.stopPropagation();
      }
      setOpen(false);
    }
    document.addEventListener("click", outside, true);
    document.addEventListener("focusin", outside);
    return () => {
      document.removeEventListener("click", outside, true);
      document.removeEventListener("focusin", outside);
    };
  }, [visible]);

  useEffect(() => {
    setSearchFailed(false);
    setSearching(!!(visible && trimmed && onRemoteSearch));
    if (!visible || !trimmed || !onRemoteSearch) return;
    let active = true;
    const timer = setTimeout(async () => {
      try {
        await onRemoteSearch(trimmed);
      } catch {
        if (active) setSearchFailed(true);
      } finally {
        if (active) setSearching(false);
      }
    }, 250);
    return () => { active = false; clearTimeout(timer); };
  }, [visible, trimmed, onRemoteSearch]);

  function toggle(candidate: string) {
    onChange(value.includes(candidate) ? value.filter((item) => item !== candidate) : [...value, candidate]);
  }

  function addCustom() {
    if (!canAdd || disabled) return;
    toggle(trimmed);
    setQuery("");
    setLimit(60);
    input.current?.focus();
  }

  return (
    <div className="peer-picker" ref={root} onKeyDown={(event) => {
      if (event.key === "Escape" && visible && !event.nativeEvent.isComposing) {
        event.preventDefault();
        event.stopPropagation();
        input.current?.focus();
        setOpen(false);
      }
    }}>
      <label htmlFor={id}>{label}</label>
      {value.length > 0 && (
        <div className="peer-chips">
          {value.map((peerId) => {
            const name = resolvePeerLabel(peerId, catalog);
            return <button type="button" className="peer-chip" key={peerId} title={peerId}
              disabled={disabled} aria-label={t("peerPicker.remove", { name, id: peerId })}
              onClick={() => toggle(peerId)}>{name} <span aria-hidden="true">×</span></button>;
          })}
          <button type="button" className="text-button" disabled={disabled} onClick={() => onChange([])}>
            {t("peerPicker.clear")}
          </button>
        </div>
      )}
      <input
        id={id} ref={input} type="search" autoComplete="off" disabled={disabled} value={query}
        placeholder={placeholder ?? t("peerPicker.placeholder")}
        aria-expanded={visible} aria-controls={visible ? `${id}-options` : undefined}
        onFocus={() => setOpen(true)} onClick={() => setOpen(true)}
        onChange={(event) => { setQuery(event.target.value); setLimit(60); setOpen(true); }}
        onKeyDown={(event) => {
          if (event.key === "Enter" && visible && !event.nativeEvent.isComposing && canAdd) {
            event.preventDefault();
            addCustom();
          }
        }}
      />
      {visible && <div className="peer-dropdown" id={`${id}-options`} role="group" aria-label={t("peerPicker.results")}>
        {peers.slice(0, limit).map((peer) => {
          const details = [...new Set([peer.remark, peer.nickname, peer.alias, peer.roomDisplayName])]
            .filter((part) => part && part !== peer.displayName && part !== peer.id);
          const badge = peer.kind === "group" ? t("peerPicker.group")
            : peer.kind === "system" ? t("peerPicker.system") : t("peerPicker.contact");
          return <label className="peer-option" key={peer.id}>
            <input type="checkbox" checked={value.includes(peer.id)} onChange={() => toggle(peer.id)} />
            <span className="status-badge">{badge}</span>
            <span>
              <strong>{peer.displayName}</strong>
              {details.length > 0 && <small className="peer-secondary">{details.join(" · ")}</small>}
              {peer.displayName !== peer.id && <small className="peer-secondary">{peer.id}</small>}
            </span>
          </label>;
        })}
        {peers.length > limit && <button type="button" className="text-button" onClick={() => setLimit((count) => count + 60)}>
          {t("peerPicker.more")}
        </button>}
        {searching && <small role="status">{t("peerPicker.searching")}</small>}
        {searchFailed && <small role="status">{t("peerPicker.searchFailed")}</small>}
        {!peers.length && !searching && <small>{t("peerPicker.empty")}</small>}
        {canAdd && <button type="button" className="text-button" onClick={addCustom}>
          {t("peerPicker.manual", { id: trimmed })}
        </button>}
      </div>}
    </div>
  );
}
