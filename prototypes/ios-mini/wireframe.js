const byId = (id) => document.getElementById(id);
const sizeButtons = [...document.querySelectorAll("[data-size]")];
const pageButtons = [...document.querySelectorAll("[data-page]")];
const detailButtons = [...document.querySelectorAll("[data-detail]")];
const tracks = [
  { title: "山间来信", artist: "林晓", duration: 212 },
  { title: "凌晨的轮渡", artist: "陈白", duration: 239 },
  { title: "迟来的晴天", artist: "林晓", duration: 197 },
];

const stage = byId("preview-stage");
const network = byId("network");
let width;
let height;
let panel = "lyrics";
let compactDetail = panel;
let currentTrack = 0;
let isPlaying = true;
let lastQuery = "";

function fitPreview() {
  const scale = Math.min(1, stage.clientWidth / width);
  stage.style.setProperty("--scaled-height", `${height * scale}px`);
  stage.style.setProperty("--scale", scale);
}

function setSize(button) {
  [width, height] = button.dataset.size.split(",").map(Number);
  stage.style.setProperty("--window-width", `${width}px`);
  stage.style.setProperty("--window-height", `${height}px`);
  byId("dimensions").textContent = `${width} × ${height} pt`;
  sizeButtons.forEach((preset) => preset.setAttribute("aria-pressed", preset === button));
  fitPreview();
  updateDetail();
}

function updateDetail() {
  const selection = width < 640 ? compactDetail : panel;
  byId("player").dataset.compactDetail = compactDetail;
  detailButtons.forEach((button) => button.setAttribute("aria-pressed", button.dataset.detail === selection));
  byId("lyrics").hidden = panel !== "lyrics";
  byId("queue").hidden = panel !== "queue";
}

function openPage(page) {
  pageButtons.forEach((button) => {
    const selected = button.dataset.page === page;
    byId(button.dataset.page).hidden = !selected;
    if (selected) button.setAttribute("aria-current", "page");
    else button.removeAttribute("aria-current");
  });
}

function formatTime(seconds) {
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
}

function trackRow(track, action) {
  const row = document.createElement("li");
  const description = document.createElement("div");
  const artist = document.createElement("small");
  artist.textContent = track.artist;
  description.append(track.title, artist);
  row.append(description);
  if (action) row.append(action);
  return row;
}

function setPlaying(value) {
  isPlaying = value;
  byId("toggle-play").textContent = isPlaying ? "Ⅱ" : "▶";
  byId("toggle-play").setAttribute("aria-label", isPlaying ? "暂停" : "播放");
}

function showTrack(index, elapsed = 0) {
  currentTrack = (index + tracks.length) % tracks.length;
  const track = tracks[currentTrack];
  byId("track-title").textContent = track.title;
  byId("track-artist").textContent = track.artist;
  byId("progress").max = track.duration;
  byId("progress").value = elapsed;
  byId("elapsed").textContent = formatTime(elapsed);
  byId("duration").textContent = formatTime(track.duration);

  const hasLyrics = currentTrack === 0;
  document.querySelector('[data-detail="lyrics"]').hidden = !hasLyrics;
  if (!hasLyrics && panel === "lyrics") panel = "queue";
  if (!hasLyrics && compactDetail === "lyrics") compactDetail = "queue";
  updateDetail();

  const upcoming = [1, 2].map((offset) => {
    const nextIndex = (currentTrack + offset) % tracks.length;
    const nextTrack = tracks[nextIndex];
    const play = document.createElement("button");
    play.type = "button";
    play.className = "row-action";
    play.textContent = "▶";
    play.setAttribute("aria-label", `播放${nextTrack.title}`);
    play.dataset.track = nextIndex;
    return trackRow(nextTrack, play);
  });
  byId("queue").replaceChildren(...upcoming);
}

function updateNetwork() {
  const mode = network.value;
  const wifi = mode === "guest" || mode === "account";
  const cellular = mode.startsWith("cellular");
  const canSearch = wifi || mode === "cellular-on";
  byId("wifi-tools").hidden = !wifi;
  byId("account-label").textContent = mode === "account" ? "网易云账号" : "登录";
  byId("account-content").hidden = mode !== "account";
  byId("public-playlists").hidden = !wifi;
  byId("cellular").hidden = !cellular;
  byId("cellular-toggle").textContent = canSearch ? "关闭蜂窝数据" : "使用蜂窝数据继续";
  byId("search-form").hidden = !canSearch;
  byId("offline-message").hidden = mode !== "offline";
  byId("search-results").hidden = !canSearch || !lastQuery;
  document.querySelectorAll(".download-example").forEach((action) => { action.hidden = !wifi; });
}

function showSearch(event) {
  event.preventDefault();
  const query = byId("query").value.trim();
  if (!query) return;
  lastQuery = query;
  const results = tracks
    .filter(({ title, artist }) => title.includes(query) || artist.includes(query))
    .map((track) => {
      const download = document.createElement("span");
      download.className = "download-example";
      download.textContent = "下载";
      return trackRow(track, download);
    });
  byId("result-list").replaceChildren(...results);
  byId("no-results").hidden = results.length !== 0;
  updateNetwork();
  byId("search-results").scrollIntoView({ block: "nearest" });
}

function showFolders(isOpen) {
  byId("library-root").hidden = isOpen;
  byId("library-tools").hidden = isOpen;
  byId("folder-view").hidden = !isOpen;
  byId(isOpen ? "close-folders" : "open-folders").focus();
}

sizeButtons.forEach((button) => button.addEventListener("click", () => setSize(button)));
pageButtons.forEach((button) => button.addEventListener("click", () => openPage(button.dataset.page)));
detailButtons.forEach((button) => button.addEventListener("click", () => {
  const detail = button.dataset.detail;
  compactDetail = detail;
  if (detail !== "track") panel = detail;
  updateDetail();
}));

const orders = [...document.querySelectorAll("[data-order]")];
orders.forEach((button) => button.addEventListener("click", () => {
  orders.forEach((order) => order.setAttribute("aria-pressed", order === button));
}));

byId("previous").addEventListener("click", () => showTrack(currentTrack - 1));
byId("next").addEventListener("click", () => showTrack(currentTrack + 1));
byId("toggle-play").addEventListener("click", () => setPlaying(!isPlaying));
byId("device").addEventListener("click", (event) => {
  const action = event.target.closest("button[data-track]");
  if (action) {
    showTrack(Number(action.dataset.track));
    setPlaying(true);
  }
});

network.addEventListener("change", updateNetwork);
byId("cellular-toggle").addEventListener("click", () => {
  network.value = network.value === "cellular-on" ? "cellular-off" : "cellular-on";
  updateNetwork();
});
byId("search-form").addEventListener("submit", showSearch);
byId("open-folders").addEventListener("click", () => showFolders(true));
byId("close-folders").addEventListener("click", () => showFolders(false));

setSize(sizeButtons[0]);
showTrack(currentTrack, 78);
updateNetwork();
new ResizeObserver(fitPreview).observe(stage);
