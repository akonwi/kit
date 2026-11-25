// How attachments look: thumbnails and file tiles for what you send, images
// in Kit's replies (one at the column's width, several as a filmstrip), and
// a full-screen viewer that steps through the images opened together.
import {
  createContext,
  createEffect,
  createResource,
  createSignal,
  For,
  type JSX,
  Match,
  on,
  onCleanup,
  onMount,
  Show,
  Switch,
  useContext,
} from "solid-js";
import { bytes } from "../ui/format";
import { Icon, Spinner } from "../ui/icons";
import { Viewer } from "../ui/Viewer";
import {
  focusAfterStep,
  moreBeyond,
  pageTarget,
  position,
  stepForKey,
  stepForSwipe,
  thumbWidth,
  tileWidth,
} from "./gallery";
import type { AttachmentLibrary } from "./library";
import type { Attachment } from "./projection";

/** An attachment the server has, which the viewer can open. */
export type Openable = Attachment & { id: string };

/** What the viewer shows: the attachments opened together, and which one. */
export interface Viewing {
  batch: Openable[];
  index: number;
}

export interface AttachmentsContextValue {
  library: AttachmentLibrary;
  /** Opens the viewer at one of a batch; a lone attachment is a batch of one. */
  open(batch: Openable[], index: number): void;
}

export const AttachmentsContext = createContext<AttachmentsContextValue>();

function useAttachments(): AttachmentsContextValue {
  const value = useContext(AttachmentsContext);
  if (!value) throw new Error("Attachments need an AttachmentsContext.");
  return value;
}

/** An image's square thumbnail; the image icon while it loads or if it can't. */
export function Thumbnail(props: { url: string | null | undefined; label: string; children?: JSX.Element }) {
  return (
    <span class="thumb">
      <Show when={props.url} fallback={<Icon name="image" size={20} />}>
        {(url) => <img src={url()} alt={props.label} draggable={false} />}
      </Show>
      {props.children}
    </span>
  );
}

/** A file's tile: its icon, name, and a line under it. */
export function FileTile(props: { name: string; detail: JSX.Element; children?: JSX.Element }) {
  return (
    <>
      <Icon name="file" size={20} />
      <span class="file-tile-text">
        <span class="file-tile-name">{props.name}</span>
        <span class="file-tile-detail">{props.detail}</span>
      </span>
      {props.children}
    </>
  );
}

/** The attachments of a list the server has, to open together. */
function openable(items: Attachment[]): Openable[] {
  return items.flatMap((item) => (item.id ? [{ ...item, id: item.id }] : []));
}

/** Attachments you sent: images as thumbnails, other files as tiles. */
export function SentAttachments(props: { items: Attachment[] }) {
  const context = useAttachments();
  // Opening an image steps through the message's other images.
  const images = () => openable(props.items.filter((item) => item.image));
  return (
    <Show when={props.items.length > 0}>
      <ul class="attachment-strip" aria-label="Attachments">
        <For each={props.items}>
          {(item) => (
            <li>
              <AttachmentButton
                item={item}
                batch={item.image ? images() : undefined}
                class={item.image ? "thumb-button" : "file-tile"}
              >
                <Show
                  when={item.image}
                  fallback={<FileTile name={item.filename} detail={<Size id={item.id} />} />}
                >
                  <Thumbnail url={item.id ? context.library.image(item.id) : null} label={item.filename} />
                </Show>
              </AttachmentButton>
            </li>
          )}
        </For>
      </ul>
    </Show>
  );
}

/**
 * Attachments in Kit's replies: one image at the column's width, several as
 * a filmstrip, then other files as tiles.
 */
export function ReplyAttachments(props: { items: Attachment[] }) {
  const images = () => props.items.filter((item) => item.image);
  const files = () => props.items.filter((item) => !item.image);
  return (
    <Show when={props.items.length > 0}>
      <div class="reply-attachments">
        <Switch>
          <Match when={images().length > 1}>
            <ImageStrip items={images()} />
          </Match>
          <Match when={images().length === 1 && images()[0]}>{(item) => <LoneImage item={item()} />}</Match>
        </Switch>
        <For each={files()}>
          {(item) => (
            <AttachmentButton item={item} class="file-tile">
              <FileTile name={item.filename} detail={<Size id={item.id} />} />
            </AttachmentButton>
          )}
        </For>
      </div>
    </Show>
  );
}

/** One image at the column's width, up to 240 px tall, named underneath. */
function LoneImage(props: { item: Attachment }) {
  const context = useAttachments();
  return (
    <figure class="reply-image">
      <AttachmentButton item={props.item} class="reply-image-button">
        <Show
          when={props.item.id ? context.library.image(props.item.id) : null}
          fallback={
            <span class="reply-image-placeholder">
              <Icon name="image" size={24} />
            </span>
          }
        >
          {(url) => <img src={url()} alt={props.item.filename} draggable={false} />}
        </Show>
      </AttachmentButton>
      <figcaption>
        <span>{props.item.filename}</span>
        <Size id={props.item.id} />
      </figcaption>
    </figure>
  );
}

/**
 * Several images in one row of tiles 150 px tall, each as wide as its shape,
 * scrolling sideways. A mouse pages it with ‹ and › over the ends.
 */
function ImageStrip(props: { items: Attachment[] }) {
  let row: HTMLUListElement | undefined;
  const [ends, setEnds] = createSignal({ back: false, forward: false });
  const update = () => {
    if (row) setEnds(moreBeyond(row.scrollLeft, row.clientWidth, row.scrollWidth));
  };
  onMount(() => {
    update();
    if (!row || typeof ResizeObserver === "undefined") return;
    // Tiles widen as their sizes arrive, the column resizes, and a live
    // batch grows.
    const observer = new ResizeObserver(update);
    observer.observe(row);
    createEffect(() => {
      props.items.length;
      queueMicrotask(() => {
        for (const tile of row?.children ?? []) observer.observe(tile);
        update();
      });
    });
    onCleanup(() => observer.disconnect());
  });
  const page = (direction: -1 | 1) => {
    if (!row) return;
    row.scrollTo({
      left: pageTarget(row.scrollLeft, row.clientWidth, row.scrollWidth, direction),
      behavior: "smooth",
    });
  };
  const batch = () => openable(props.items);
  return (
    <div class="image-strip">
      <ul class="image-strip-row" ref={row} aria-label="Images" onScroll={update}>
        <For each={props.items}>
          {(item) => (
            <li>
              <StripTile item={item} batch={batch()} />
            </li>
          )}
        </For>
      </ul>
      {/* For a mouse; a keyboard tabs through the tiles, which scroll into view. */}
      <Show when={ends().back}>
        <button
          type="button"
          class="strip-page"
          data-end="back"
          tabindex={-1}
          aria-label="Earlier images"
          onClick={() => page(-1)}
        >
          <Icon name="back" size={16} />
        </button>
      </Show>
      <Show when={ends().forward}>
        <button
          type="button"
          class="strip-page"
          data-end="forward"
          tabindex={-1}
          aria-label="Later images"
          onClick={() => page(1)}
        >
          <Icon name="chevRight" size={16} />
        </button>
      </Show>
    </div>
  );
}

/**
 * A filmstrip tile, sized from the image's dimensions before it arrives. One
 * that failed keeps its size and offers Retry.
 */
function StripTile(props: { item: Attachment; batch: Openable[] }) {
  const context = useAttachments();
  const id = props.item.id;
  const info = () => (id ? context.library.info(id) : null);
  const style = () => ({ "inline-size": `${tileWidth(info()?.width, info()?.height)}px` });
  const url = () => (id ? context.library.image(id) : null);
  return (
    <Show
      when={!(id && url() === null)}
      fallback={
        <div class="strip-tile" data-failed="" style={style()} title={props.item.filename}>
          <span>Couldn’t load</span>
          <button
            type="button"
            class="link"
            aria-label={`Retry ${props.item.filename}`}
            onClick={() => id && context.library.retryImage(id)}
          >
            Retry
          </button>
        </div>
      }
    >
      <AttachmentButton item={props.item} batch={props.batch} class="strip-tile" style={style()}>
        <Show when={url()} fallback={<Icon name="image" size={20} />}>
          {(src) => <img src={src()} alt={props.item.filename} draggable={false} />}
        </Show>
      </AttachmentButton>
    </Show>
  );
}

/**
 * Opens the viewer, at the attachment in its batch when it has one; an
 * attachment the server never named can't be opened.
 */
function AttachmentButton(props: {
  item: Attachment;
  batch?: Openable[];
  class: string;
  style?: JSX.CSSProperties;
  children: JSX.Element;
}) {
  const context = useAttachments();
  const id = props.item.id;
  const open = () => {
    if (!id) return;
    const batch = props.batch ?? [{ ...props.item, id }];
    context.open(
      batch,
      Math.max(
        0,
        batch.findIndex((item) => item.id === id),
      ),
    );
  };
  return (
    <button
      type="button"
      class={props.class}
      style={props.style}
      disabled={!id}
      aria-label={`Open ${props.item.filename}`}
      onClick={open}
    >
      {props.children}
    </button>
  );
}

/** The attachment's size once the server says it. */
function Size(props: { id: string | undefined }) {
  const context = useAttachments();
  const info = () => (props.id ? context.library.info(props.id) : null);
  return (
    <span class="mono">
      <Show when={info()} fallback={info() === null ? "Not available" : ""}>
        {(value) => bytes(value().size)}
      </Show>
    </span>
  );
}

/** Saves an attachment under its name. */
export async function download(library: AttachmentLibrary, id: string, filename: string): Promise<void> {
  const url = URL.createObjectURL(await library.blob(id));
  const link = document.createElement("a");
  link.href = url;
  link.download = filename;
  document.body.append(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 10_000);
}

/**
 * The full-screen viewer. It takes a history entry, so Back closes it as
 * well as × and Escape. An image fits the screen and pinches to zoom; on a
 * laptop a click shows it at full size. A text file shows as plain text.
 * Opened from a batch, ‹ and ›, the arrow keys and a swipe step through it,
 * and a strip of thumbnails along the bottom jumps to one.
 */
export function AttachmentViewer(props: {
  viewing: Viewing | undefined;
  onStep(index: number): void;
  onClose(): void;
}) {
  const current = () => props.viewing?.batch[props.viewing.index];
  const count = () => props.viewing?.batch.length ?? 0;
  // Every way of stepping goes through here: stepping onto an end disables
  // its button, so focus moves to the other one.
  let steps: HTMLElement | undefined;
  const stepTo = (next: number) => {
    const focused = document.activeElement;
    const end =
      focused instanceof HTMLElement && focused.classList.contains("viewer-step")
        ? (focused.dataset.end as "back" | "forward")
        : undefined;
    props.onStep(next);
    const target = focusAfterStep(end, next, count());
    if (target) steps?.querySelector<HTMLButtonElement>(`.viewer-step[data-end="${target}"]`)?.focus();
  };
  // The keys step wherever focus is, even after the focused control goes
  // away with the image it belonged to.
  const keydown = (event: KeyboardEvent) => {
    const viewing = props.viewing;
    if (!viewing || viewing.batch.length < 2 || event.altKey || event.ctrlKey || event.metaKey) return;
    if (event.defaultPrevented) return;
    const next = stepForKey(event.key, viewing.index, viewing.batch.length);
    if (next === undefined) return;
    event.preventDefault();
    if (next !== viewing.index) stepTo(next);
  };
  document.addEventListener("keydown", keydown);
  onCleanup(() => document.removeEventListener("keydown", keydown));
  return (
    <Viewer
      open={Boolean(current())}
      label={current()?.filename ?? "Attachment"}
      onClose={() => props.onClose()}
    >
      {(close) => (
        <Show when={props.viewing}>
          {(viewing) => (
            <>
              <ViewerBody
                viewing={viewing()}
                paneRef={(element) => {
                  steps = element;
                }}
                onStep={stepTo}
                onClose={close}
              />
              <Show when={count() > 1}>
                <ViewerThumbnails viewing={viewing()} onStep={stepTo} />
              </Show>
            </>
          )}
        </Show>
      )}
    </Viewer>
  );
}

/** The batch along the viewer's bottom, the image in view ringed. */
function ViewerThumbnails(props: { viewing: Viewing; onStep(index: number): void }) {
  const context = useAttachments();
  const buttons: HTMLButtonElement[] = [];
  createEffect(() => {
    buttons[props.viewing.index]?.scrollIntoView?.({ block: "nearest", inline: "center" });
  });
  return (
    <footer class="viewer-thumbs">
      <ol aria-label="Images">
        <For each={props.viewing.batch}>
          {(item, index) => {
            const info = () => context.library.info(item.id);
            const url = () => (item.image ? context.library.image(item.id) : null);
            return (
              <li>
                <button
                  type="button"
                  ref={(element) => {
                    buttons[index()] = element;
                  }}
                  style={{ "inline-size": `${thumbWidth(info()?.width, info()?.height)}px` }}
                  aria-label={`Show ${item.filename}`}
                  aria-current={index() === props.viewing.index ? "true" : undefined}
                  onClick={() => props.onStep(index())}
                >
                  <Show when={url()} fallback={<Icon name="image" size={16} />}>
                    {(src) => <img src={src()} alt="" draggable={false} />}
                  </Show>
                </button>
              </li>
            );
          }}
        </For>
      </ol>
    </footer>
  );
}

function ViewerBody(props: {
  viewing: Viewing;
  paneRef(element: HTMLElement): void;
  onStep(index: number): void;
  onClose(): void;
}) {
  const context = useAttachments();
  const index = () => props.viewing.index;
  const count = () => props.viewing.batch.length;
  const attachment = () => props.viewing.batch[index()] as Openable;
  const meta = () => {
    const where = position(index(), count());
    const value = context.library.info(attachment().id);
    const parts = where ? [where] : [];
    if (value) {
      parts.push(bytes(value.size));
      if (value.width && value.height) parts.push(`${value.width} × ${value.height}`);
    }
    return parts.join(" · ");
  };
  const [zoomed, setZoomed] = createSignal(false);
  // Each image starts unzoomed.
  createEffect(
    on(
      () => attachment().id,
      () => setZoomed(false),
      { defer: true },
    ),
  );
  // A sideways swipe steps, unless the image is zoomed or two fingers pinch.
  let touch: { x: number; y: number } | undefined;
  const touchStart = (event: TouchEvent) => {
    const point = event.touches[0];
    touch = event.touches.length === 1 && point ? { x: point.clientX, y: point.clientY } : undefined;
  };
  const touchEnd = (event: TouchEvent) => {
    const start = touch;
    touch = undefined;
    const point = event.changedTouches[0];
    if (!start || !point || count() < 2 || zoomed() || (window.visualViewport?.scale ?? 1) > 1.01) return;
    const step = stepForSwipe(point.clientX - start.x, point.clientY - start.y);
    const next = index() + step;
    if (step !== 0 && next >= 0 && next < count()) props.onStep(next);
  };
  return (
    <>
      <header class="viewer-bar">
        <button type="button" class="icon-button" aria-label="Close" onClick={() => props.onClose()}>
          <Icon name="close" />
        </button>
        <div class="viewer-title">
          <h2>{attachment().filename}</h2>
          <p class="mono muted">{meta()}</p>
        </div>
        <button
          type="button"
          class="icon-button"
          aria-label="Download"
          onClick={() => void download(context.library, attachment().id, attachment().filename)}
        >
          <Icon name="download" />
        </button>
      </header>
      <div
        ref={props.paneRef}
        class="viewer-pane"
        data-batch={count() > 1 || undefined}
        onTouchStart={touchStart}
        onTouchEnd={touchEnd}
      >
        {/* Keyed: each attachment gets its own stage, with nothing of the last one's. */}
        <Show when={attachment()} keyed>
          {(shown) => <ViewerStage attachment={shown} zoomed={zoomed()} onZoom={setZoomed} />}
        </Show>
        <Show when={count() > 1}>
          <button
            type="button"
            class="viewer-step"
            data-end="back"
            aria-label="Previous image"
            disabled={index() === 0}
            onClick={() => props.onStep(index() - 1)}
          >
            <Icon name="back" size={18} />
          </button>
          <button
            type="button"
            class="viewer-step"
            data-end="forward"
            aria-label="Next image"
            disabled={index() === count() - 1}
            onClick={() => props.onStep(index() + 1)}
          >
            <Icon name="chevRight" size={18} />
          </button>
        </Show>
      </div>
    </>
  );
}

/** One attachment's stage; its zoom starts off. */
function ViewerStage(props: { attachment: Openable; zoomed: boolean; onZoom(zoomed: boolean): void }) {
  const context = useAttachments();
  const { id, filename, image } = props.attachment;
  const [text] = createResource(
    () => (image ? undefined : id),
    async (value) => (await context.library.blob(value)).text(),
  );
  return (
    <div class="viewer-stage" data-kind={image ? "image" : "text"}>
      <Switch>
        <Match when={image}>
          <ViewerImage
            url={context.library.image(id)}
            label={filename}
            zoomed={props.zoomed}
            onZoom={props.onZoom}
          />
        </Match>
        <Match when={text.error}>
          <p class="muted">This file couldn’t be loaded.</p>
        </Match>
        <Match when={text.state === "ready"}>
          <pre class="viewer-text">{text()}</pre>
        </Match>
        <Match when={true}>
          <Spinner size={18} />
        </Match>
      </Switch>
    </div>
  );
}

function ViewerImage(props: {
  url: string | null | undefined;
  label: string;
  zoomed: boolean;
  onZoom(zoomed: boolean): void;
}) {
  const zoomed = () => props.zoomed;
  const setZoomed = (value: boolean) => props.onZoom(value);
  return (
    <Switch fallback={<Spinner size={18} />}>
      <Match when={props.url === null}>
        <p class="muted">This image couldn’t be loaded.</p>
      </Match>
      <Match when={props.url}>
        {(url) => (
          <button
            type="button"
            class="viewer-zoom"
            aria-pressed={zoomed()}
            aria-label="Actual size"
            data-zoomed={zoomed() || undefined}
            onClick={() => setZoomed(!zoomed())}
          >
            <img src={url()} alt={props.label} draggable={false} />
          </button>
        )}
      </Match>
    </Switch>
  );
}
