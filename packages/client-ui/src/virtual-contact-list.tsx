import { memo, useEffect, useRef, useState, type RefObject } from "react";
import type { NativeContact } from "@agent-wechat/shared";
import { HubAvatar } from "./avatars.tsx";
import type { Connection } from "./connection.ts";
import { t, useLanguage } from "./i18n.ts";
import { Icon } from "./ui.tsx";

const OVERSCAN = 12;
const DEFAULT_ROW_HEIGHT = 58;

type RowActions = {
  connection: Connection;
  account: string;
  onSelect: (id: string) => void;
  onDetails: (contact: { id: string; displayName: string }) => void;
};

const ContactRow = memo(function ContactRow({
  contact,
  index,
  connection,
  account,
  onSelect,
  onDetails,
}: RowActions & { contact: NativeContact; index: number }) {
  useLanguage();
  const name = contact.displayName || contact.id;
  return (
    <div className="contact-list-row" data-contact-index={index}>
      <button className="chat-row contact-list-main" onClick={() => onSelect(contact.id)}>
        <HubAvatar connection={connection} account={account} username={contact.id} name={name} />
        <div className="chat-copy"><strong>{name}</strong><p className="preview">{contact.username}</p></div>
      </button>
      <button
        className="contact-list-details icon-btn"
        aria-label={t("contactsUi.detailsFor", { name })}
        onClick={() => onDetails({ id: contact.id, displayName: name })}
      >
        <Icon name="panel" />
      </button>
    </div>
  );
});

export function VirtualizedContactList({
  contacts,
  scrollContainerRef,
  connection,
  account,
  onSelect,
  onDetails,
}: RowActions & {
  contacts: readonly NativeContact[];
  scrollContainerRef: RefObject<HTMLDivElement | null>;
}) {
  const count = contacts.length;
  const content = useRef<HTMLDivElement>(null);
  const rowHeight = useRef(DEFAULT_ROW_HEIGHT);
  const [window, setWindow] = useState({ start: 0, end: OVERSCAN, height: DEFAULT_ROW_HEIGHT });
  const [focused, setFocused] = useState<{ id: string; index: number } | null>(null);

  useEffect(() => {
    const scroller = scrollContainerRef.current;
    if (!scroller) return;

    scroller.scrollTop = 0;
    const update = () => {
      const height = rowHeight.current;
      const top = Math.max(0, scroller.scrollTop);
      const start = Math.min(Math.max(0, count - 1), Math.max(0, Math.floor(top / height) - OVERSCAN));
      const end = Math.min(count, Math.max(start + 1, Math.ceil((top + scroller.clientHeight) / height) + OVERSCAN));
      setWindow((prev) =>
        prev.start === start && prev.end === end && prev.height === height
          ? prev
          : { start, end, height },
      );
    };
    const measure = () => {
      const height = content.current?.querySelector(".contact-list-row")?.getBoundingClientRect().height;
      if (height) rowHeight.current = height;
      update();
    };

    let frame: number | null = null;
    const onScroll = () => {
      if (frame !== null) return;
      frame = requestAnimationFrame(() => {
        frame = null;
        update();
      });
    };
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(scroller);
    scroller.addEventListener("scroll", onScroll, { passive: true });
    return () => {
      observer.disconnect();
      scroller.removeEventListener("scroll", onScroll);
      if (frame !== null) cancelAnimationFrame(frame);
    };
  }, [account, count, scrollContainerRef]);

  const start = Math.min(window.start, Math.max(0, count - 1));
  const end = Math.min(count, Math.max(window.end, start + 1));
  const ranges = [{ start, end }];
  // Keep the focused row and its immediate neighbors mounted so native Tab
  // order and focus survive even when the user scrolls away from that row.
  const focusedIndex = !focused ? -1 : contacts[focused.index]?.id === focused.id
    ? focused.index
    : contacts.findIndex((contact) => contact.id === focused.id);
  if (focusedIndex >= 0) {
    const nearby = { start: Math.max(0, focusedIndex - 1), end: Math.min(count, focusedIndex + 2) };
    if (nearby.end < start) ranges.unshift(nearby);
    else if (nearby.start > end) ranges.push(nearby);
    else ranges[0] = { start: Math.min(start, nearby.start), end: Math.max(end, nearby.end) };
  }

  return (
    <div
      ref={content}
      style={{ display: "grid", gridTemplateColumns: "minmax(0, 1fr)", overflowAnchor: "none" }}
      onFocus={(event) => {
        const row = (event.target as HTMLElement).closest<HTMLElement>(".contact-list-row");
        const index = Number(row?.dataset.contactIndex);
        const contact = contacts[index];
        if (contact) setFocused((prev) => prev?.id === contact.id && prev.index === index
          ? prev
          : { id: contact.id, index });
      }}
      onBlur={(event) => {
        if (!event.currentTarget.contains(event.relatedTarget)) setFocused(null);
      }}
    >
      {ranges.flatMap(({ start, end }, rangeIndex) => {
        const gap = start - (ranges[rangeIndex - 1]?.end ?? 0);
        const rows = contacts.slice(start, end).map((contact, offset) => (
          <ContactRow
            key={contact.id}
            contact={contact}
            index={start + offset}
            connection={connection}
            account={account}
            onSelect={onSelect}
            onDetails={onDetails}
          />
        ));
        return gap > 0
          ? [<div key={`spacer:${rangeIndex}`} aria-hidden="true" style={{ height: gap * window.height }} />, ...rows]
          : rows;
      })}
      <div aria-hidden="true" style={{ height: (count - ranges[ranges.length - 1].end) * window.height }} />
    </div>
  );
}
