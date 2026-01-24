import os
from google.oauth2 import service_account
from googleapiclient.discovery import build
import googleapiclient.http

# Load service account credentials
SERVICE_ACCOUNT_FILE = 'ipf-scripts-6796b1cb66de.json'  # Update with your new JSON credentials
SCOPES = ['https://www.googleapis.com/auth/youtube.upload']

# Authenticate using the service account
credentials = service_account.Credentials.from_service_account_file(
    SERVICE_ACCOUNT_FILE, scopes=SCOPES)

# Build the YouTube service
youtube_service = build('youtube', 'v3', credentials=credentials)

# Function to upload a video
def upload_video(file, title, description, category_id, tags):
    request_body = {
        'snippet': {
            'title': title,
            'description': description,
            'categoryId': category_id,
            'tags': tags
        },
        'status': {
            'privacyStatus': 'public'  # Change to 'unlisted' or 'private' if needed
        }
    }

    media_file = googleapiclient.http.MediaFileUpload(file, mimetype='video/*')
    request = youtube_service.videos().insert(
        part='snippet,status',
        body=request_body,
        media_body=media_file
    )

    # Execute the upload
    response = request.execute()
    print(f"Uploaded Video ID: {response['id']}")

# Example video upload
upload_video(
    'MOCK_2026-01-14.mp4', 
    'Your Video Title', 
    'Your Video Description', 
    '22', 
    ['tag1', 'tag2']
)
