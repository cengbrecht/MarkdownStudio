(function () {
  'use strict';

  if (new URLSearchParams(window.location.search).get('fileDrop') !== '1') return;

  function hasFiles(event) {
    return event.isTrusted && event.dataTransfer?.types.includes('Files');
  }

  document.addEventListener('dragover', function (event) {
    if (!hasFiles(event)) return;
    event.preventDefault();
    event.stopPropagation();
    event.dataTransfer.dropEffect = 'copy';
  }, true);

  document.addEventListener('drop', function (event) {
    if (!hasFiles(event)) return;
    event.preventDefault();
    event.stopPropagation();

    const files = Array.from(event.dataTransfer.items)
      .filter(item => item.kind === 'file' && !item.webkitGetAsEntry?.()?.isDirectory)
      .map(item => item.getAsFile())
      .filter(Boolean);
    const bridge = window.chrome?.webview;
    if (files.length === 0 || typeof bridge?.postMessageWithAdditionalObjects !== 'function') return;

    try {
      bridge.postMessageWithAdditionalObjects({ type: 'filesDropped' }, files);
    } catch (error) {
      console.warn('Could not pass dropped files to Markdown Studio.', error);
    }
  }, true);
})();
