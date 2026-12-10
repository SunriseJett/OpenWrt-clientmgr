'use strict';

return {
	whoami: function() {
		http.prepare_content('application/json; charset=UTF-8');
		http.write_json({ ip: http.getenv('REMOTE_ADDR') ?? '' });
	}
};
