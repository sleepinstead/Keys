import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import '@fontsource-variable/inter/index.css';
import '@fontsource-variable/geist-mono/index.css';
import './styles.css';
import { App } from './App.tsx';

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
);

if ('serviceWorker' in navigator) {
  void navigator.serviceWorker.register('/keys-offline.js').catch(() => {
    // Keys can run normally when the browser does not permit an offline page.
  });
}
