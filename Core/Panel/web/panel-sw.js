self.addEventListener('fetch', (event) => {
  if (event.request.mode !== 'navigate') return;
  event.respondWith(fetch(event.request).catch(() => new Response(
    'LaLune Panel: сервер недоступен. Проверь подключение и обнови страницу.',
    {status: 503, headers: {'Content-Type': 'text/plain; charset=utf-8'}},
  )));
});
