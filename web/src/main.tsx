import { StrictMode } from 'react';
import { Tooltip } from '@base-ui/react/tooltip';
import { createRoot } from 'react-dom/client';
import '@fontsource-variable/inter/index.css';
import '@fontsource-variable/geist-mono/index.css';
import './styles.css';
import { App } from './App.tsx';

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <Tooltip.Provider delay={450}>
      <App />
    </Tooltip.Provider>
  </StrictMode>,
);

// Let a previously installed Keys worker retire itself as soon as the app is reachable.
if ('serviceWorker' in navigator) {
  void navigator.serviceWorker.getRegistration().then((registration) => {
    const worker = registration?.active ?? registration?.waiting ?? registration?.installing;
    if (worker?.scriptURL === new URL('/keys-offline.js', location.origin).href) return registration?.update();
  }).catch(() => {});
}
