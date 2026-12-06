// The phone remote's page, served over HTTPS so the phone's browser lets it use what a page on
// the local network can't (microphone, motion sensors, clipboard), and its meeting point: the
// phone and the Mac send each other a few messages here to set up WebRTC, then talk directly,
// over the local network. Nothing they say after that comes here.
//
// A room is named by a hash of the pairing code, so the code itself never reaches the server.
// The Mac waits in its room (one socket); each phone that opens the page joins it. The room
// only passes messages between them, tagged with the phone's number; it keeps nothing.

import { DurableObject } from "cloudflare:workers";

interface Env {
  ROOMS: DurableObjectNamespace<Room>;
  ASSETS: Fetcher;
}

const ROOM_RE = /^[0-9a-f]{64}$/;
const MAX_MESSAGE = 64 * 1024;

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    const match = url.pathname.match(/^\/signal\/([0-9a-f]{64})$/);
    if (match) {
      if (req.headers.get("Upgrade") !== "websocket") return new Response("websocket only", { status: 426 });
      const role = url.searchParams.get("role");
      if (role !== "mac" && role !== "phone") return new Response("bad role", { status: 400 });
      return env.ROOMS.get(env.ROOMS.idFromName(match[1])).fetch(req);
    }
    return env.ASSETS.fetch(req);
  },
};

export class Room extends DurableObject<Env> {
  private next = 1;

  async fetch(req: Request): Promise<Response> {
    const role = new URL(req.url).searchParams.get("role")!;
    const pair = new WebSocketPair();
    if (role === "mac") {
      // One Mac per room: a new socket (the Mac reconnected) replaces the old one.
      for (const old of this.ctx.getWebSockets("mac")) old.close(1000, "replaced");
      this.ctx.acceptWebSocket(pair[1], ["mac"]);
      for (const phone of this.ctx.getWebSockets("phone")) phone.send(JSON.stringify({ t: "room", mac: true }));
    } else {
      const id = String(Date.now() * 1000 + (this.next++ % 1000));
      this.ctx.acceptWebSocket(pair[1], ["phone", "p" + id]);
      pair[1].serializeAttachment({ id });
      // The phone hears whether the Mac is here now.
      pair[1].send(JSON.stringify({ t: "room", mac: this.ctx.getWebSockets("mac").length > 0 }));
    }
    return new Response(null, { status: 101, webSocket: pair[0] });
  }

  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (typeof message !== "string" || message.length > MAX_MESSAGE) return;
    let m: Record<string, unknown>;
    try {
      m = JSON.parse(message);
    } catch {
      return;
    }
    const tags = this.ctx.getTags(ws);
    if (tags.includes("mac")) {
      // To one phone, by its number.
      const to = typeof m.to === "string" ? m.to : "";
      delete m.to;
      for (const phone of this.ctx.getWebSockets("p" + to)) phone.send(JSON.stringify(m));
    } else {
      const { id } = ws.deserializeAttachment() as { id: string };
      m.from = id;
      for (const mac of this.ctx.getWebSockets("mac")) mac.send(JSON.stringify(m));
    }
  }

  async webSocketClose(ws: WebSocket): Promise<void> {
    const tags = this.ctx.getTags(ws);
    if (tags.includes("mac")) {
      for (const phone of this.ctx.getWebSockets("phone")) phone.send(JSON.stringify({ t: "room", mac: false }));
    } else {
      const { id } = ws.deserializeAttachment() as { id: string };
      for (const mac of this.ctx.getWebSockets("mac")) mac.send(JSON.stringify({ t: "bye", from: id }));
    }
  }
}
