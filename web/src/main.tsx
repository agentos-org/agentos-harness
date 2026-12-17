import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import App from './App';
import { isHarnessDesktopRuntime } from './shellBridge';
import './index.css';

function applyPackagedFontPlatform(): void {
  const isAgentOSHosted = window.location.protocol === 'agentos-app:' || window.parent !== window;
  if (isAgentOSHosted || !isHarnessDesktopRuntime()) return;

  const platform = `${navigator.platform} ${navigator.userAgent}`.toLowerCase();
  if (platform.includes('mac')) {
    document.documentElement.dataset.fontPlatform = 'mac';
  } else if (platform.includes('win')) {
    document.documentElement.dataset.fontPlatform = 'windows';
  }
}

applyPackagedFontPlatform();

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
);
