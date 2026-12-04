// The offscreen document cannot take focus for the async Clipboard API.
const box = document.getElementById('clip');

async function clearIfCurrent(expected) {
  box.value = '';
  box.focus();
  box.select();
  if (!document.execCommand('paste')) return;
  const current = box.value;
  box.value = '';
  const bytes = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(current));
  if (btoa(String.fromCharCode(...new Uint8Array(bytes))) !== expected) return;
  if (!document.execCommand('paste') || box.value !== current) {
    box.value = '';
    return;
  }
  box.value = '\u200b';
  box.select();
  document.execCommand('copy');
}

chrome.runtime.onMessage.addListener((msg, sender, respond) => {
  if (sender.id !== chrome.runtime.id || msg?.target !== 'offscreen' || msg.type !== 'keys:clear-clipboard') return false;
  void clearIfCurrent(msg.digest).then(() => respond(), () => respond());
  return true;
});
