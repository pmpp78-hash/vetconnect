// Calls straight between browsers (WebRTC, one connection per pair of people).
// Supabase Realtime only carries the set-up messages, on a private channel whose
// access is decided by can_join_call() (migration 0021). Audio and video never
// go through a server, so two very strict networks may fail to connect.
import { supabase } from "./supabase.js";

export const MAX_PEOPLE = 4; // everyone uploads to everyone else
// STUN only tells each browser its public address
const ICE_SERVERS = [{ urls: ["stun:stun.cloudflare.com:3478", "stun:stun.l.google.com:19302"] }];
const GONE_AFTER_MS = 15000;
const GIVE_UP_MS = 25000; // browsers may never report a connection that cannot be made
const VIDEO = { width: { ideal: 960 }, height: { ideal: 540 }, facingMode: "user" };

let leaving = Promise.resolve(); // a channel must be gone before its topic is joined again

const mediaError = (err) => new Error(
  err?.name === "NotAllowedError" ? "Permita o acesso ao microfone e à câmara no navegador para entrar na chamada."
  : err?.name === "NotFoundError" ? "Não foi encontrado nenhum microfone neste dispositivo."
  : err?.name === "NotReadableError" ? "O microfone ou a câmara estão a ser usados por outra aplicação."
  : "Não foi possível usar o microfone ou a câmara."
);

async function openDevices(audioOnly) {
  const open = (video) => navigator.mediaDevices.getUserMedia({ audio: true, video });
  try {
    return await open(audioOnly ? false : VIDEO);
  } catch (err) {
    if (audioOnly || err?.name === "NotAllowedError") throw mediaError(err);
    // No camera, or it is busy: join with sound only
    return open(false).catch((e) => { throw mediaError(e); });
  }
}

// Resolves to a call once the channel accepts us; throws an Error with a message to show.
//   call.getState() -> { stream, mic, cam, sharing, peers:[{id,name,stream,mic,cam,status}], ended }
//   status: "connecting" | "connected" | "failed";  ended: null or a message
export async function joinCall({ topic, name, audioOnly }) {
  if (!navigator.mediaDevices?.getUserMedia || typeof RTCPeerConnection === "undefined") {
    throw new Error("Este navegador não suporta chamadas.");
  }
  await leaving;
  const devices = await openDevices(audioOnly);

  const myId = crypto.randomUUID();
  const peers = new Map();
  const listeners = new Set();
  let audio = devices.getAudioTracks()[0];
  let camera = devices.getVideoTracks()[0] || null;
  let screen = null;
  let mic = true;
  let ended = null;
  let closed = false;
  let localStream = null;
  let state;

  const videoTrack = () => screen || camera;
  const emit = () => {
    state = {
      stream: localStream, mic, cam: !!camera, sharing: !!screen, ended,
      peers: [...peers.values()].map(({ id, name: n, stream, mic: m, cam, status }) => ({ id, name: n, stream, mic: m, cam, status })),
    };
    listeners.forEach((fn) => fn());
  };
  const refreshLocal = () => { localStream = new MediaStream([videoTrack()].filter(Boolean)); emit(); };

  const channel = supabase.channel(topic, { config: { private: true, broadcast: { self: false } } });
  const send = (type, data = {}, to) => channel.send({ type: "broadcast", event: "signal", payload: { from: myId, to, type, ...data } });
  const about = () => ({ name, mic, cam: !!videoTrack() });

  const attachTracks = (peer) => {
    for (const t of peer.pc.getTransceivers()) {
      t.direction = "sendrecv";
      t.sender.replaceTrack(t.receiver.track.kind === "audio" ? audio : videoTrack()).catch(console.error);
    }
  };
  const replaceVideo = () => peers.forEach(attachTracks);

  // Only the peer with the lower id ever makes offers, so the two sides never clash
  const makesOffer = (peer) => myId < peer.id;
  const offer = async (peer, options) => {
    await peer.pc.setLocalDescription(await peer.pc.createOffer(options));
    send("offer", { sdp: peer.pc.localDescription.sdp }, peer.id);
  };
  // Signals about one peer are handled one at a time, in order
  const queue = (peer, task) => {
    peer.tasks = peer.tasks.then(() => peers.get(peer.id) === peer && task()).catch(console.error);
  };

  const removePeer = (peer) => {
    clearTimeout(peer.goneTimer); clearTimeout(peer.giveUpTimer); clearTimeout(peer.iceTimer);
    peers.delete(peer.id);
    peer.pc.close();
    emit();
  };

  const addPeer = (id, info) => {
    const pc = new RTCPeerConnection({ iceServers: ICE_SERVERS });
    const peer = { id, pc, ...info, status: "connecting", stream: new MediaStream(), tasks: Promise.resolve(), candidates: [], early: [], restarts: 0, wasConnected: false };
    peers.set(id, peer);
    peer.giveUpTimer = setTimeout(() => { peer.status = "failed"; emit(); }, GIVE_UP_MS);
    pc.ontrack = ({ track }) => { peer.stream = new MediaStream([...peer.stream.getTracks(), track]); emit(); };
    // Candidates come in bursts; grouping them keeps under the Realtime rate limit
    pc.onicecandidate = ({ candidate }) => {
      if (!candidate) return;
      peer.candidates.push(candidate.toJSON());
      if (peer.iceTimer) return;
      peer.iceTimer = setTimeout(() => {
        peer.iceTimer = null;
        send("ice", { candidates: peer.candidates.splice(0) }, id);
      }, 150);
    };
    pc.onconnectionstatechange = () => {
      const s = pc.connectionState;
      if (s === "connected") {
        clearTimeout(peer.goneTimer); peer.goneTimer = null;
        clearTimeout(peer.giveUpTimer);
        peer.status = "connected"; peer.wasConnected = true; peer.restarts = 0;
      } else if (s === "disconnected" || s === "failed") {
        if (makesOffer(peer) && peer.restarts < 2) { peer.restarts++; queue(peer, () => offer(peer, { iceRestart: true })); }
        if (peer.status === "connected") peer.status = "connecting";
        // Someone who was here and stops answering has left (closed laptop, lost network)
        if (peer.wasConnected && !peer.goneTimer) peer.goneTimer = setTimeout(() => removePeer(peer), GONE_AFTER_MS);
      } else return;
      emit();
    };
    emit();
    if (makesOffer(peer)) queue(peer, async () => {
      pc.addTransceiver("audio"); pc.addTransceiver("video");
      attachTracks(peer);
      await offer(peer);
    });
    return peer;
  };

  const receive = ({ from, to, type, ...data }) => {
    if (closed || from === myId || (to && to !== myId)) return;
    const info = { name: String(data.name || "Utilizador"), mic: data.mic !== false, cam: !!data.cam };
    let peer = peers.get(from);
    if (type === "hello" || type === "welcome") {
      if (!peer && peers.size >= MAX_PEOPLE - 1) { if (type === "hello") send("full", {}, from); return; }
      if (type === "hello") send("welcome", about(), from);
      if (peer) { Object.assign(peer, info); emit(); } else addPeer(from, info);
      return;
    }
    if (type === "full") { leave(`Esta chamada já tem ${MAX_PEOPLE} pessoas, o máximo possível.`); return; }
    if (!peer) return;
    if (type === "bye") removePeer(peer);
    else if (type === "state") { Object.assign(peer, info); emit(); }
    else if (type === "offer" || type === "answer") queue(peer, async () => {
      await peer.pc.setRemoteDescription({ type, sdp: data.sdp });
      if (type === "offer") {
        attachTracks(peer);
        await peer.pc.setLocalDescription(await peer.pc.createAnswer());
        send("answer", { sdp: peer.pc.localDescription.sdp }, from);
      }
      for (const c of peer.early.splice(0)) await peer.pc.addIceCandidate(c);
    });
    else if (type === "ice") queue(peer, async () => {
      if (!peer.pc.remoteDescription) { peer.early.push(...data.candidates); return; }
      for (const c of data.candidates) await peer.pc.addIceCandidate(c);
    });
  };

  const onPageHide = () => leave();
  function leave(reason = null) {
    if (closed) return;
    closed = true;
    window.removeEventListener("pagehide", onPageHide);
    send("bye");
    [...peers.values()].forEach(removePeer);
    [audio, camera, screen].forEach((t) => t?.stop());
    ended = reason;
    emit();
    leaving = supabase.removeChannel(channel).catch(console.error);
  }

  const sayState = () => { emit(); send("state", about()); };
  const call = {
    subscribe: (fn) => { listeners.add(fn); return () => listeners.delete(fn); },
    getState: () => state,
    leave: () => leave(),
    toggleMic: () => { mic = !mic; audio.enabled = mic; sayState(); },
    // Off really stops the camera, so its light goes out
    toggleCam: async () => {
      if (camera) { camera.stop(); camera = null; }
      else {
        const stream = await navigator.mediaDevices.getUserMedia({ video: VIDEO }).catch((e) => { throw e?.name === "NotFoundError" ? new Error("Não foi encontrada nenhuma câmara.") : mediaError(e); });
        if (closed) { stream.getTracks().forEach((t) => t.stop()); return; }
        camera = stream.getVideoTracks()[0];
      }
      replaceVideo(); refreshLocal(); sayState();
    },
    toggleScreen: async () => {
      const stop = () => {
        if (!screen) return;
        screen.stop(); screen = null;
        if (!closed) { replaceVideo(); refreshLocal(); sayState(); }
      };
      if (screen) { stop(); return; }
      let stream;
      try { stream = await navigator.mediaDevices.getDisplayMedia({ video: true }); }
      catch (e) { if (e?.name === "NotAllowedError") return; throw new Error("Não foi possível partilhar o ecrã."); }
      if (closed) { stream.getTracks().forEach((t) => t.stop()); return; }
      screen = stream.getVideoTracks()[0];
      screen.onended = stop; // the browser's own "stop sharing" button
      replaceVideo(); refreshLocal(); sayState();
    },
  };

  refreshLocal();
  channel.on("broadcast", { event: "signal" }, ({ payload }) => receive(payload));
  try {
    await supabase.realtime.setAuth();
    await new Promise((resolve, reject) => {
      channel.subscribe((status, err) => {
        if (status === "SUBSCRIBED") { resolve(); if (!closed) send("hello", about()); } // again after a reconnection
        else if (status === "CHANNEL_ERROR" || status === "TIMED_OUT") { if (err) console.error(err); reject(new Error("Não foi possível entrar na chamada. Confirme que tem acesso e tente novamente.")); }
      });
    });
  } catch (err) {
    closed = true;
    [audio, camera].forEach((t) => t?.stop());
    leaving = supabase.removeChannel(channel).catch(console.error);
    throw err;
  }
  window.addEventListener("pagehide", onPageHide);
  return call;
}
